#!/usr/bin/env bash
# =============================================================================
# scan-image.sh — scanne l'image RÉELLEMENT DÉPLOYÉE, et refuse de scanner
#                 autre chose en silence.
#
# CE QU'IL CORRIGE (incident 2026-09-02)
# Le workflow précédent scannait `saas-v1.0.3`, un tag figé dans son YAML au
# temps de Dokploy. La production tourne sous Nomad depuis, sur la série
# `vNN.0-veridian.<sha>`. Le contrôle a donc rougi 61 fois d'affilée sur une
# image que plus rien ne faisait tourner, pendant que l'image réellement en
# service n'était JAMAIS scannée. Personne n'a agi (le rouge était devenu du
# bruit), et GitHub a fini par désactiver le workflow pour inactivité du dépôt.
#
# ── TROIS ÉTATS, JAMAIS DEUX ────────────────────────────────────────────────
#   0  l'image déployée a été scannée, aucune CVE CRITICAL/HIGH corrigeable
#   1  ÉCHEC : des CVE CRITICAL/HIGH corrigeables sont présentes dans l'image
#      qui tourne en production
#   2  MESURE NON ABOUTIE : on n'a pas pu scanner, ou on n'a pas pu prouver
#      qu'on scannait la bonne image. Le 2 DOMINE le 1 : un rouge se voit, un
#      non-abouti se lit comme un vert.
#
# ── LES DEUX AUTOTESTS, AVANT DE CONCLURE QUOI QUE CE SOIT ──────────────────
# 1. La sonde d'existence doit savoir dire OUI *et* savoir dire NON. On lui
#    présente un tag connu-présent et un tag connu-absent. Si elle répond la
#    même chose aux deux, elle ne mesure rien : NON ABOUTIE. Une absence ne se
#    prouve qu'avec une présence à côté.
# 2. La cible déclarée doit exister ET ne pas avoir décroché du flux de builds.
#    C'est le fusible anti-relique : le jour où la production avance sans que
#    `image-deployee.tsv` suive, le contrôle le DIT au lieu de scanner
#    tranquillement une image périmée pendant un an.
#
# ⚠️ Piège GHCR déjà payé : un 404 a trois causes distinctes — le tag n'existe
# pas · le jeton n'a pas la portée (il faut l'ÉCHANGER sur ghcr.io/token, on ne
# présente PAS un PAT en Bearer) · l'en-tête Accept ne contient pas le type de
# manifeste OCI. Les trois sont traitées ci-dessous ; ne pas « simplifier ».
# =============================================================================
set -uo pipefail

OK=0
ECHEC=1
NON_ABOUTIE=2

RACINE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
MANIFESTE="${IMAGE_DEPLOYEE_MANIFESTE:-$RACINE/scripts/ci/image-deployee.tsv}"

# Écart maximal toléré entre la version déclarée déployée et la plus récente
# construite. 1 est normal (une image est buildée avant d'être déployée).
# Au-delà, la déclaration a décroché de la réalité.
ECART_MAX="${ECART_MAJEUR_MAX:-1}"

ACCEPT='application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.docker.distribution.manifest.list.v2+json'

rouge() { printf '\033[31m%s\033[0m\n' "$*"; }
vert()  { printf '\033[32m%s\033[0m\n' "$*"; }
jaune() { printf '\033[33m%s\033[0m\n' "$*"; }
gris()  { printf '\033[2m%s\033[0m\n' "$*"; }

non_abouti() {
  rouge "⚠️  MESURE NON ABOUTIE — ce n'est PAS « rien à signaler »."
  rouge "   $*"
  exit "$NON_ABOUTIE"
}

# ── 1. Lire la cible déclarée ───────────────────────────────────────────────
[ -r "$MANIFESTE" ] || non_abouti "manifeste illisible : $MANIFESTE"

ligne="$(grep -v '^[[:space:]]*#' "$MANIFESTE" | grep -v '^[[:space:]]*$' | awk -F'\t' '$1=="prod"{print;exit}')"
[ -n "$ligne" ] || non_abouti "aucune ligne « prod » dans $MANIFESTE : on ne sait pas quelle image scanner."

IMAGE="$(printf '%s' "$ligne" | cut -f2)"
TAG="$(printf '%s' "$ligne" | cut -f3)"
RELEVE="$(printf '%s' "$ligne" | cut -f4)"
[ -n "$IMAGE" ] && [ -n "$TAG" ] || non_abouti "ligne « prod » incomplète (colonnes séparées par des TABULATIONS ?) : $ligne"

# `ghcr.io/christ-roy/notifuse-veridian` -> `christ-roy/notifuse-veridian`
DEPOT_OCI="${IMAGE#ghcr.io/}"
[ "$DEPOT_OCI" != "$IMAGE" ] || non_abouti "seul ghcr.io est géré par cette sonde ; image déclarée : $IMAGE"

echo "cible déclarée : $IMAGE:$TAG"
gris  "relevé         : $RELEVE"
gris  "autorité réelle: nomad-v raw job inspect notifuse | grep '\"image\"'"
echo

# ── 2. Jeton GHCR : ÉCHANGE, jamais un PAT présenté en Bearer ───────────────
command -v curl >/dev/null 2>&1 || non_abouti "curl absent : la sonde d'existence ne peut pas tourner."
command -v python3 >/dev/null 2>&1 || non_abouti "python3 absent : la sonde d'existence ne peut pas tourner."

# Un aléa réseau ne doit pas produire un NON ABOUTI quotidien : un contrôle qui
# crie faux tous les matins cesse d'être lu en trois semaines, et c'est
# exactement comme ça que le précédent est mort. On réessaie donc avant de
# conclure — mais on conclut NON ABOUTI si ça persiste, jamais « rien à signaler ».
reponse_jeton=''
for essai in 1 2 3; do
  if reponse_jeton="$(curl -sS --max-time 30 --retry 2 --retry-delay 3 --retry-all-errors \
        "https://ghcr.io/token?scope=repository:${DEPOT_OCI}:pull&service=ghcr.io" 2>&1)"; then
    break
  fi
  gris "échange de jeton GHCR : essai $essai/3 en échec ($reponse_jeton)"
  [ "$essai" -lt 3 ] && sleep 5
done
[ -n "$reponse_jeton" ] || non_abouti "échange de jeton GHCR injoignable après 3 essais."
JETON="$(printf '%s' "$reponse_jeton" | python3 -c 'import sys,json
try: print(json.load(sys.stdin).get("token",""))
except Exception: print("")')"
[ -n "$JETON" ] || non_abouti "échange de jeton GHCR sans jeton dans la réponse (portée refusée ?) : $reponse_jeton"

# Code HTTP du manifeste d'un tag. Aucun `| head` ici : on veut CE code-là.
code_http() {
  curl -sS --max-time 60 --retry 2 --retry-delay 3 --retry-all-errors \
       -o /dev/null -w '%{http_code}' \
       -H "Authorization: Bearer $JETON" -H "Accept: $ACCEPT" \
       "https://ghcr.io/v2/${DEPOT_OCI}/manifests/$1" 2>/dev/null
}

# ── 3. AUTOTEST de la sonde : elle doit savoir dire OUI *et* NON ────────────
# Sans ça, « le tag n'existe pas » et « je regarde au mauvais endroit »
# rendent le même verdict.
TAG_ABSENT="autotest-tag-qui-nexiste-pas-$$"
code_absent="$(code_http "$TAG_ABSENT")"
if [ "$code_absent" != "404" ]; then
  non_abouti "la sonde ne sait pas dire NON : un tag volontairement inexistant rend HTTP $code_absent au lieu de 404.
   Tant qu'elle ne discrimine pas, un « tag introuvable » ne prouverait rien."
fi
gris "autotest sonde : un tag inexistant rend bien 404 ✓"

# ── 4. La cible déclarée existe-t-elle ? ────────────────────────────────────
code_cible="$(code_http "$TAG")"
case "$code_cible" in
  200) gris "autotest sonde : la cible déclarée rend bien 200 ✓" ;;
  404) non_abouti "le tag déclaré déployé n'existe PAS dans le registre : $IMAGE:$TAG
   La sonde vient de prouver qu'elle sait distinguer 200 et 404, donc ce 404 est réel.
   Corriger scripts/ci/image-deployee.tsv à partir de : nomad-v raw job inspect notifuse" ;;
  *)   non_abouti "le registre répond HTTP $code_cible sur $IMAGE:$TAG (ni 200 ni 404) : on ne sait pas ce qu'on scannerait." ;;
esac

# ── 5. Fusible anti-relique : la cible a-t-elle décroché du flux de builds ? ─
liste="$(curl -sS --max-time 60 -H "Authorization: Bearer $JETON" \
        --retry 2 --retry-delay 3 --retry-all-errors "https://ghcr.io/v2/${DEPOT_OCI}/tags/list?n=1000" 2>/dev/null)"
majeure_max="$(printf '%s' "$liste" | python3 -c '
import sys,json,re
try: tags=json.load(sys.stdin).get("tags") or []
except Exception: sys.exit(0)
v=[int(m.group(1)) for t in tags for m in [re.match(r"^v(\d+)\.\d+-veridian\.",t)] if m]
print(max(v) if v else "")')"

majeure_cible="$(printf '%s' "$TAG" | sed -n 's/^v\([0-9]\{1,\}\)\..*/\1/p')"

if [ -z "$majeure_max" ] || [ -z "$majeure_cible" ]; then
  jaune "fusible anti-relique NON APPLICABLE : versions illisibles (déclarée « $TAG », plus récente construite « ${majeure_max:-?} »)."
  jaune "Le scan continue, mais rien ne garantit que la cible est à jour."
else
  ecart=$(( majeure_max - majeure_cible ))
  if [ "$ecart" -gt "$ECART_MAX" ]; then
    non_abouti "la cible déclarée a DÉCROCHÉ du flux de builds : déployé déclaré v${majeure_cible}, dernier construit v${majeure_max} (écart ${ecart} > ${ECART_MAX}).
   C'est exactement la panne de 2026-09-02 : scanner une relique pendant que la production tourne ailleurs.
   Relever la vérité et corriger scripts/ci/image-deployee.tsv :
     nomad-v raw job inspect notifuse | grep '\"image\"'"
  fi
  gris "fusible anti-relique : déployé v${majeure_cible}, dernier construit v${majeure_max}, écart ${ecart} ≤ ${ECART_MAX} ✓"
fi
echo

# ── 6. Le scan lui-même ─────────────────────────────────────────────────────
command -v trivy >/dev/null 2>&1 || non_abouti "trivy absent : aucun scan n'a eu lieu. Ne PAS lire ça comme « aucune CVE »."

echo "▓ Trivy — CVE CRITICAL/HIGH corrigeables sur l'image en production"
trivy image \
  --severity CRITICAL,HIGH \
  --ignore-unfixed \
  --pkg-types os,library \
  --timeout 10m \
  --no-progress \
  --exit-code "$ECHEC" \
  "$IMAGE:$TAG"
rc=$?

case "$rc" in
  0) vert "✅ $IMAGE:$TAG — aucune CVE CRITICAL/HIGH corrigeable." ; exit "$OK" ;;
  1) rouge "❌ $IMAGE:$TAG — CVE CRITICAL/HIGH corrigeables présentes dans l'image QUI TOURNE EN PRODUCTION."
     rouge "   Le correctif ne se fait PAS ici : ce dépôt ne build rien."
     rouge "   Il se fait dans Christ-Roy/notifuse-veridian (rebuild sur base à jour),"
     rouge "   puis le nouveau tag se déploie et se reporte dans scripts/ci/image-deployee.tsv."
     exit "$ECHEC" ;;
  *) non_abouti "trivy s'est terminé sur le code $rc : le scan n'a pas abouti, ce n'est pas un verdict de sécurité." ;;
esac
