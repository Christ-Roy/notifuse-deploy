#!/usr/bin/env bash
# =============================================================================
# verifier.sh — LE lanceur des contrôles d'un dépôt Veridian.
#
# EXEMPLAIRE DE RÉFÉRENCE. Il se COPIE tel quel dans un dépôt, sous
# `scripts/ci/verifier.sh`. Rien dedans n'est propre à un projet : tout ce qui
# est propre au projet vit dans `scripts/ci/controles.tsv`, à côté.
#
# Le standard qu'il applique, en une page :
#   ~/veridian/standards/controles-portables/CLAUDE.md
#
# La liste de ce qu'il faut jouer vit dans le manifeste, à un seul endroit. Ce
# script la joue. Le hook pre-push appelle le palier `rapide`, la forge appelle
# `complet`, et les autres paliers du projet. Le YAML n'énumère plus rien : il
# installe, puis il appelle. Changer de forge devient cinq lignes d'appel au
# lieu d'une réécriture de workflows, et un développeur rejoue exactement la CI
# en local.
#
#   ./scripts/ci/verifier.sh rapide
#   ./scripts/ci/verifier.sh complet --arret-au-premier
#   ./scripts/ci/verifier.sh --liste            (tout le manifeste)
#   ./scripts/ci/verifier.sh --liste rapide     (un palier)
#   ./scripts/ci/verifier.sh --verifier-manifeste
#
# ── TROIS ÉTATS, JAMAIS DEUX ────────────────────────────────────────────────
#   0  tous les contrôles du palier ont tourné et sont verts
#   1  au moins un contrôle a ÉCHOUÉ
#   2  MESURE NON ABOUTIE — un contrôle n'a PAS PU tourner (introuvable, outil
#      absent, secret absent, dossier absent), ou le palier est inconnu, ou
#      AUCUN contrôle n'a été joué.
#
# Le code 2 DOMINE le code 1 : un contrôle qui n'a pas pu tourner est pire
# qu'un contrôle rouge, parce qu'un rouge se voit et qu'un non-abouti se lit
# comme un vert. Un contrôle sauté n'est JAMAIS compté comme réussi, et il
# n'est jamais silencieux.
#
# ── POURQUOI DU BASH ET DU TSV, ET PAS DU NODE ET DU YAML ───────────────────
# Bash : le lanceur doit pouvoir rendre son verdict AVANT que les dépendances
# soient installées — c'est précisément le cas où il doit dire « mesure non
# aboutie » plutôt que planter. Un lanceur en .mjs dépendrait de ce qu'il est
# censé contrôler, et il attirerait de la logique dans la configuration.
# TSV : une ligne par contrôle, un diff git lisible, greppable sans outil, et
# aucune dépendance d'analyse. Un YAML de plus n'aurait rien apporté qu'une
# grammaire supplémentaire à connaître.
# =============================================================================
set -u

RACINE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
MANIFESTE="${CONTROLES_MANIFESTE:-$RACINE/scripts/ci/controles.tsv}"

OK=0
ECHEC=1
NON_ABOUTIE=2

rouge()  { printf '\033[31m%s\033[0m\n' "$*"; }
vert()   { printf '\033[32m%s\033[0m\n' "$*"; }
jaune()  { printf '\033[33m%s\033[0m\n' "$*"; }
gris()   { printf '\033[2m%s\033[0m\n' "$*"; }

usage() {
  sed -n '2,45p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# ─────────────────────────────────────────────────────────────────────────────
# Lecture du manifeste. Remplit les tableaux parallèles M_*.
# Rend NON_ABOUTIE si le fichier manque ou si une ligne est malformée : une
# ligne qu'on ne comprend pas est un contrôle qu'on ne joue pas, donc ça se
# signale, ça ne se saute pas.
# ─────────────────────────────────────────────────────────────────────────────
M_PALIERS=(); M_NOM=(); M_DOSSIER=(); M_CMD=(); M_EXIG=(); M_RAISON=()

lire_manifeste() {
  if [ ! -r "$MANIFESTE" ]; then
    rouge "⚠️  MESURE NON ABOUTIE : manifeste illisible ou absent : $MANIFESTE"
    return "$NON_ABOUTIE"
  fi
  local n=0 ligne p nom dos cmd exi rai reste
  while IFS= read -r ligne || [ -n "$ligne" ]; do
    n=$((n + 1))
    case "$ligne" in ''|'#'*) continue ;; esac
    IFS=$'\t' read -r p nom dos cmd exi rai reste <<<"$ligne"
    if [ -z "${rai:-}" ] || [ -n "${reste:-}" ]; then
      rouge "⚠️  MESURE NON ABOUTIE : ligne $n du manifeste malformée (6 colonnes séparées par UNE tabulation attendues)."
      gris  "   → $ligne"
      return "$NON_ABOUTIE"
    fi
    M_PALIERS+=("$p"); M_NOM+=("$nom"); M_DOSSIER+=("$dos")
    M_CMD+=("$cmd");   M_EXIG+=("$exi"); M_RAISON+=("$rai")
  done <"$MANIFESTE"

  if [ "${#M_NOM[@]}" -eq 0 ]; then
    rouge "⚠️  MESURE NON ABOUTIE : le manifeste ne déclare AUCUN contrôle."
    return "$NON_ABOUTIE"
  fi
  return "$OK"
}

# Le palier $2 figure-t-il dans la liste $1 (« a,b,c ») ?
porte_palier() {
  case ",$1," in *",$2,"*) return 0 ;; esac
  return 1
}

paliers_declares() {
  local i p
  for i in "${!M_NOM[@]}"; do
    IFS=',' read -r -a p <<<"${M_PALIERS[$i]}"
    printf '%s\n' "${p[@]}"
  done | sort -u
}

# ─────────────────────────────────────────────────────────────────────────────
# Est-ce que cette commande EXISTE vraiment ? Rend 0 si oui, sinon écrit la
# raison sur la sortie standard et rend 1.
# ─────────────────────────────────────────────────────────────────────────────
commande_existe() {
  local dossier="$1" cmd="$2" mot1 mot2 mot3 pkg
  read -r mot1 mot2 mot3 _ <<<"$cmd"

  if [ ! -d "$RACINE/$dossier" ]; then
    echo "dossier absent : $dossier"; return 1
  fi

  if [ "$mot1" = "npm" ] && [ "$mot2" = "run" ]; then
    pkg="$RACINE/$dossier/package.json"
    [ -r "$pkg" ] || { echo "package.json illisible dans $dossier"; return 1; }
    command -v node >/dev/null 2>&1 || { echo "node absent du PATH, impossible de vérifier le script npm"; return 1; }
    node -e '
      const fs = require("fs");
      const p = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
      process.exit((p.scripts && p.scripts[process.argv[2]]) ? 0 : 1);
    ' "$pkg" "$mot3" 2>/dev/null && return 0
    echo "script npm « $mot3 » absent de $dossier/package.json"; return 1
  fi

  command -v "$mot1" >/dev/null 2>&1 && return 0
  echo "exécutable « $mot1 » absent du PATH"; return 1
}

# Les exigences déclarées sont-elles satisfaites ? Seules `outil:` et `secret:`
# sont vérifiables ici sans rien appeler ; `reseau`, `postgres` et `cible-live`
# sont documentaires, c'est le contrôle lui-même qui les fait rougir.
exigences_satisfaites() {
  local exi="$1" e nom
  [ "$exi" = "-" ] && return 0
  IFS=',' read -r -a __e <<<"$exi"
  for e in "${__e[@]}"; do
    case "$e" in
      outil:*)
        nom="${e#outil:}"
        command -v "$nom" >/dev/null 2>&1 || { echo "outil requis absent du PATH : $nom"; return 1; }
        ;;
      secret:*)
        nom="${e#secret:}"
        [ -n "${!nom:-}" ] || { echo "variable d'environnement requise vide ou absente : $nom"; return 1; }
        ;;
    esac
  done
  return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# AUTOTEST — le mécanisme s'éprouve sur des cas dont il connaît la réponse
# AVANT de conclure quoi que ce soit. Sans ça, un lanceur cassé rendrait un
# palier entièrement vert sans avoir rien exécuté, ce qui est exactement le
# faux vert que ce fichier existe pour empêcher.
# ─────────────────────────────────────────────────────────────────────────────
autotest() {
  local c
  ( cd "$RACINE" && true  >/dev/null 2>&1 ); c=$?
  [ "$c" -eq 0 ] || { rouge "⚠️  MESURE NON ABOUTIE : l'autotest du lanceur échoue (un succès est vu comme un échec)."; return 1; }
  ( cd "$RACINE" && false >/dev/null 2>&1 ); c=$?
  [ "$c" -ne 0 ] || { rouge "⚠️  MESURE NON ABOUTIE : l'autotest du lanceur échoue (un échec est vu comme un succès)."; return 1; }
  if commande_existe "." "npm run ce-script-npm-n-existe-pas-8f3a" >/dev/null 2>&1; then
    rouge "⚠️  MESURE NON ABOUTIE : l'autotest du lanceur échoue (un script npm inexistant est déclaré présent)."
    return 1
  fi

  # Le cas symétrique — un script npm qui EXISTE doit être vu présent — a besoin
  # d'un nom réel. On le prend dans le package.json du dépôt plutôt que de le
  # coder en dur, pour que ce fichier reste copiable tel quel d'un projet à
  # l'autre. S'il n'y a ni package.json ni script, ce demi-autotest ne peut pas
  # se jouer : on le DIT, on ne le passe pas sous silence.
  local temoin=""
  if [ -r "$RACINE/package.json" ] && command -v node >/dev/null 2>&1; then
    temoin="$(node -e '
      const p = require(process.argv[1]);
      const s = Object.keys((p && p.scripts) || {});
      process.stdout.write(s.length ? s[0] : "");
    ' "$RACINE/package.json" 2>/dev/null)"
  fi
  if [ -n "$temoin" ]; then
    if ! commande_existe "." "npm run $temoin" >/dev/null 2>&1; then
      rouge "⚠️  MESURE NON ABOUTIE : l'autotest du lanceur échoue (le script npm « $temoin », qui existe, est déclaré absent)."
      return 1
    fi
  else
    jaune "⚠️  autotest partiel : aucun script npm témoin trouvé à la racine, le cas « présent » n'a pas pu être éprouvé."
  fi
  return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# --liste
# ─────────────────────────────────────────────────────────────────────────────
lister() {
  local filtre="${1:-}" i affiches=0
  echo "Manifeste : $MANIFESTE"
  [ -n "$filtre" ] && echo "Palier    : $filtre"
  echo
  for i in "${!M_NOM[@]}"; do
    if [ -n "$filtre" ]; then porte_palier "${M_PALIERS[$i]}" "$filtre" || continue; fi
    affiches=$((affiches + 1))
    printf '%-26s [%s]\n' "${M_NOM[$i]}" "${M_PALIERS[$i]}"
    printf '   sert à   %s\n' "${M_RAISON[$i]}"
    printf '   commande (cd %s && %s)\n' "${M_DOSSIER[$i]}" "${M_CMD[$i]}"
    [ "${M_EXIG[$i]}" = "-" ] || printf '   exige    %s\n' "${M_EXIG[$i]}"
    echo
  done
  echo "→ $affiches contrôle(s). Paliers déclarés : $(paliers_declares | tr '\n' ' ')"
  if [ -n "$filtre" ] && [ "$affiches" -eq 0 ]; then
    rouge "⚠️  MESURE NON ABOUTIE : palier inconnu « $filtre »."
    return "$NON_ABOUTIE"
  fi
  return "$OK"
}

# ─────────────────────────────────────────────────────────────────────────────
# --verifier-manifeste : chaque commande déclarée existe-t-elle RÉELLEMENT ?
# Ne joue rien. Attrape le contrôle fantôme, celui qui est déclaré, jamais
# exécutable, et dont l'absence ne se remarque que le jour où on en a besoin.
# ─────────────────────────────────────────────────────────────────────────────
verifier_manifeste() {
  local i motif noms_vus="" pb=0 total=0 externes=0 mot1
  echo "Vérification du manifeste : $MANIFESTE"
  echo
  for i in "${!M_NOM[@]}"; do
    total=$((total + 1))
    case " $noms_vus " in
      *" ${M_NOM[$i]} "*) rouge "✗ ${M_NOM[$i]} : nom en double dans le manifeste"; pb=$((pb + 1)) ;;
    esac
    noms_vus="$noms_vus ${M_NOM[$i]}"
    if motif="$(commande_existe "${M_DOSSIER[$i]}" "${M_CMD[$i]}")"; then
      vert "✓ ${M_NOM[$i]}"
      continue
    fi
    # Un outil externe DÉCLARÉ dans la colonne « exigences » et absent de CETTE
    # machine n'est pas un contrôle fantôme : c'est un contrôle qui s'installe
    # là où il tourne (Trivy, posé par scripts/ci/install-trivy.sh sur le
    # runner). On le distingue, sinon il noierait un vrai fantôme dans le bruit.
    read -r mot1 _ <<<"${M_CMD[$i]}"
    if porte_palier "$(printf '%s' "${M_EXIG[$i]}")" "outil:$mot1"; then
      jaune "⚠️  ${M_NOM[$i]} : $motif — déclaré comme exigence, absent de CETTE machine"
      externes=$((externes + 1))
      continue
    fi
    rouge "✗ ${M_NOM[$i]} : $motif"
    pb=$((pb + 1))
  done
  echo
  if [ "$total" -eq 0 ]; then
    rouge "⚠️  MESURE NON ABOUTIE : aucun contrôle à vérifier."
    return "$NON_ABOUTIE"
  fi
  if [ "$pb" -gt 0 ]; then
    rouge "⚠️  MESURE NON ABOUTIE : $pb contrôle(s) déclaré(s) mais introuvable(s) sur $total."
    return "$NON_ABOUTIE"
  fi
  vert "✓ Les $((total - externes)) contrôles déclarés existent réellement."
  [ "$externes" -gt 0 ] && jaune "  ($externes exigent un outil externe absent d'ici ; ils rendront NON ABOUTIE tant qu'il n'est pas installé, jamais un vert.)"
  return "$OK"
}

# ─────────────────────────────────────────────────────────────────────────────
# Jouer un palier
# ─────────────────────────────────────────────────────────────────────────────
jouer() {
  local palier="$1" arret="$2"
  local i total=0 joues=0 verts=0 rouges=0 abouti_non=0 debut fin code motif
  local -a rapport=()

  for i in "${!M_NOM[@]}"; do
    porte_palier "${M_PALIERS[$i]}" "$palier" && total=$((total + 1))
  done

  if [ "$total" -eq 0 ]; then
    rouge "⚠️  MESURE NON ABOUTIE : palier inconnu « $palier », aucun contrôle ne le porte."
    gris  "   Paliers déclarés : $(paliers_declares | tr '\n' ' ')"
    gris  "   → ./scripts/ci/verifier.sh --liste"
    return "$NON_ABOUTIE"
  fi

  echo "═══ palier « $palier » — $total contrôle(s) — $(date '+%H:%M:%S') ═══"
  echo

  local numero=0
  for i in "${!M_NOM[@]}"; do
    porte_palier "${M_PALIERS[$i]}" "$palier" || continue
    numero=$((numero + 1))
    printf '→ %d/%d %s — %s\n' "$numero" "$total" "${M_NOM[$i]}" "${M_RAISON[$i]}"

    if ! motif="$(exigences_satisfaites "${M_EXIG[$i]}")"; then
      jaune "  ⚠️  NON ABOUTIE — $motif"
      rapport+=("NON_ABOUTIE|${M_NOM[$i]}|$motif|${M_DOSSIER[$i]}|${M_CMD[$i]}")
      abouti_non=$((abouti_non + 1))
      [ "$arret" = "oui" ] && break
      echo; continue
    fi

    if ! motif="$(commande_existe "${M_DOSSIER[$i]}" "${M_CMD[$i]}")"; then
      jaune "  ⚠️  NON ABOUTIE — $motif"
      rapport+=("NON_ABOUTIE|${M_NOM[$i]}|$motif|${M_DOSSIER[$i]}|${M_CMD[$i]}")
      abouti_non=$((abouti_non + 1))
      [ "$arret" = "oui" ] && break
      echo; continue
    fi

    debut=$SECONDS
    ( cd "$RACINE/${M_DOSSIER[$i]}" && eval "${M_CMD[$i]}" )
    code=$?
    fin=$((SECONDS - debut))
    joues=$((joues + 1))

    if [ "$code" -eq 0 ]; then
      vert "  ✓ ${M_NOM[$i]} (${fin}s)"
      verts=$((verts + 1))
    elif [ "$code" -eq 127 ]; then
      # 127 = commande introuvable : le contrôle n'a pas tourné, il n'a pas échoué.
      jaune "  ⚠️  NON ABOUTIE — commande introuvable à l'exécution (code 127), ${fin}s"
      rapport+=("NON_ABOUTIE|${M_NOM[$i]}|commande introuvable à l'exécution (code 127)|${M_DOSSIER[$i]}|${M_CMD[$i]}")
      abouti_non=$((abouti_non + 1))
      [ "$arret" = "oui" ] && break
    elif [ "$code" -eq "$NON_ABOUTIE" ]; then
      # 2 = le contrôle applique le contrat des TROIS ÉTATS et dit lui-même
      # qu'il n'a pas abouti. Le compter comme un échec effacerait précisément
      # le troisième état que ce lanceur existe pour préserver — et ferait
      # afficher « le contrôle a échoué » là où la vérité est « le contrôle n'a
      # pas pu mesurer ». Constaté le 2026-09-02 sur notifuse-deploy : la forge
      # a annoncé des CVE en production alors que le scan n'avait jamais tourné,
      # sa cible étant périmée.
      jaune "  ⚠️  NON ABOUTIE — le contrôle rend le code 2 : il n'a pas pu mesurer (${fin}s)"
      rapport+=("NON_ABOUTIE|${M_NOM[$i]}|le contrôle rend le code 2 : mesure non aboutie|${M_DOSSIER[$i]}|${M_CMD[$i]}")
      abouti_non=$((abouti_non + 1))
      [ "$arret" = "oui" ] && break
    else
      rouge "  ✗ ${M_NOM[$i]} — code $code (${fin}s)"
      rapport+=("ECHEC|${M_NOM[$i]}|code de sortie $code|${M_DOSSIER[$i]}|${M_CMD[$i]}")
      rouges=$((rouges + 1))
      [ "$arret" = "oui" ] && break
    fi
    echo
  done

  echo "═══ compte rendu — palier « $palier » ═══"
  printf '  déclarés %d · exécutés %d · verts %d · ÉCHECS %d · NON ABOUTIES %d\n' \
    "$total" "$joues" "$verts" "$rouges" "$abouti_non"
  echo

  if [ "${#rapport[@]}" -gt 0 ]; then
    echo "Ce qui ne va pas, et la commande qui le reproduit :"
    echo
    local ligne etat nom raison dossier cmd
    for ligne in "${rapport[@]}"; do
      IFS='|' read -r etat nom raison dossier cmd <<<"$ligne"
      if [ "$etat" = "ECHEC" ]; then rouge "  ✗ ÉCHEC        $nom — $raison"
      else                           jaune "  ⚠️  NON ABOUTIE $nom — $raison"; fi
      gris "      cd $RACINE/$dossier && $cmd"
    done
    echo
  fi

  # Refuser de conclure sur zéro. « 0 contrôle joué, tout va bien » est le faux
  # vert que ce lanceur existe pour empêcher.
  if [ "$joues" -eq 0 ]; then
    rouge "⚠️  MESURE NON ABOUTIE : AUCUN contrôle n'a été exécuté sur les $total déclarés."
    rouge "   Ce n'est PAS un succès. Réparer les causes ci-dessus avant de conclure."
    return "$NON_ABOUTIE"
  fi

  # Le non-abouti domine l'échec : un rouge se voit, un non-abouti se lit vert.
  if [ "$abouti_non" -gt 0 ]; then
    rouge "⚠️  MESURE NON ABOUTIE ($abouti_non) — $rouges échec(s) par ailleurs. Palier « $palier » NON PROUVÉ."
    return "$NON_ABOUTIE"
  fi
  if [ "$rouges" -gt 0 ]; then
    rouge "✗ palier « $palier » ROUGE — $rouges échec(s) sur $total."
    return "$ECHEC"
  fi
  vert "✓ palier « $palier » vert — $verts/$total contrôles exécutés et réussis."
  return "$OK"
}

# ─────────────────────────────────────────────────────────────────────────────
main() {
  local palier="" mode="jouer" arret="non"
  while [ $# -gt 0 ]; do
    case "$1" in
      --liste)               mode="liste" ;;
      --verifier-manifeste)  mode="verifier" ;;
      --arret-au-premier)    arret="oui" ;;
      -h|--help)             usage; return "$OK" ;;
      -*) rouge "⚠️  MESURE NON ABOUTIE : option inconnue « $1 »."; usage; return "$NON_ABOUTIE" ;;
      *)  if [ -n "$palier" ]; then
            rouge "⚠️  MESURE NON ABOUTIE : un seul palier à la fois (« $palier » puis « $1 »)."
            return "$NON_ABOUTIE"
          fi
          palier="$1" ;;
    esac
    shift
  done

  lire_manifeste || return "$NON_ABOUTIE"

  case "$mode" in
    liste)    lister "$palier"; return $? ;;
    verifier) autotest || return "$NON_ABOUTIE"; verifier_manifeste; return $? ;;
  esac

  if [ -z "$palier" ]; then
    rouge "⚠️  MESURE NON ABOUTIE : aucun palier demandé."
    gris  "   Paliers déclarés : $(paliers_declares | tr '\n' ' ')"
    usage
    return "$NON_ABOUTIE"
  fi

  autotest || return "$NON_ABOUTIE"
  jouer "$palier" "$arret"
}

main "$@"
