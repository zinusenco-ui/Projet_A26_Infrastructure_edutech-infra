#!/usr/bin/env bash
# =============================================================================
#  test-pilier3.sh — Validation automatique : TLS, HTTP/2, en-têtes, rate
#  limiting et étanchéité des réseaux Docker.
#  À lancer sur srv-web, depuis la racine du dépôt :  ./tests/test-pilier3.sh [IP]
#  (IP par défaut : 127.0.0.1 ; ex. 10.10.10.10 depuis un poste du LAN)
# =============================================================================
set -uo pipefail   # pas de -e : on veut exécuter tous les tests même si l'un échoue

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IP="${1:-127.0.0.1}"
CA="$REPO_ROOT/docker/nginx/certs/ca.crt"
PORTAIL="portail.edutech.local"
API="api.edutech.local"
COMPOSE=(docker compose -f "$REPO_ROOT/docker/docker-compose.yml")

PASS=0; FAIL=0
ok()   { echo -e "  \e[32m[OK]\e[0m   $1"; PASS=$((PASS+1)); }
ko()   { echo -e "  \e[31m[ÉCHEC]\e[0m $1"; FAIL=$((FAIL+1)); }
check() { if eval "$2" >/dev/null 2>&1; then ok "$1"; else ko "$1"; fi; }

# curl qui résout les noms vers l'IP testée (pas besoin du DNS pour tester)
c() { curl -s --cacert "$CA" --resolve "$PORTAIL:443:$IP" --resolve "$API:443:$IP" --resolve "$PORTAIL:80:$IP" "$@"; }

[[ -f "$CA" ]] || { echo "CA introuvable : lancez d'abord scripts/gen-certs.sh"; exit 2; }

echo "== 1. Conteneurs =="
for svc in nginx portal api db; do
    check "Service $svc en bonne santé" \
        "[[ \$(docker inspect -f '{{.State.Health.Status}}' \$(${COMPOSE[*]} ps -q $svc)) == healthy ]]"
done

echo "== 2. HTTPS et TLS =="
check "HTTP redirige vers HTTPS (301)" \
    "[[ \$(c -o /dev/null -w '%{http_code}' http://$PORTAIL/) == 301 ]]"
check "Portail accessible en HTTPS avec certificat valide (200)" \
    "[[ \$(c -o /dev/null -w '%{http_code}' https://$PORTAIL/) == 200 ]]"
check "HTTP/2 négocié" \
    "[[ \$(c --http2 -o /dev/null -w '%{http_version}' https://$PORTAIL/) == 2 ]]"
check "TLS 1.3 accepté" \
    "c --tlsv1.3 -o /dev/null https://$PORTAIL/"
check "TLS 1.1 refusé" \
    "! c --tlsv1.1 --tls-max 1.1 -o /dev/null https://$PORTAIL/"
check "Nom d'hôte inconnu rejeté à la poignée TLS" \
    "! curl -sk -o /dev/null https://$IP/"

echo "== 3. En-têtes de sécurité =="
# shellcheck disable=SC2034  # utilisée via eval dans check()
HEADERS="$(c -D - -o /dev/null https://$PORTAIL/)"
for h in "strict-transport-security" "content-security-policy" "x-content-type-options: nosniff" \
         "x-frame-options: DENY" "referrer-policy" "permissions-policy"; do
    check "En-tête $h" "grep -qi '^$h' <<< \"\$HEADERS\""
done
check "Version de nginx masquée" "! grep -qiE '^server: nginx/[0-9]' <<< \"\$HEADERS\""

echo "== 4. API et base de données =="
check "Santé API + BD via le portail (/api/health)" \
    "c https://$PORTAIL/api/health | grep -q '\"database\":\"ok\"'"
check "Catalogue des cours servi (api.edutech.local/courses)" \
    "c https://$API/courses | grep -q '420-3R4-VL'"
check "Méthode POST refusée sur l'API (403)" \
    "[[ \$(c -X POST -o /dev/null -w '%{http_code}' https://$API/courses) == 403 ]]"
check "Documentation /docs désactivée (404)" \
    "[[ \$(c -o /dev/null -w '%{http_code}' https://$API/docs) == 404 ]]"

echo "== 5. Limitation de débit =="
# shellcheck disable=SC2034  # utilisée via eval dans check()
CODES="$(for _ in $(seq 1 40); do c -o /dev/null -w '%{http_code}\n' https://$API/health; done)"
check "Rafale de 40 requêtes : réponses 429 obtenues" "grep -q 429 <<< \"\$CODES\""

echo "== 6. Étanchéité des réseaux Docker =="
# On vérifie d'abord que "nc" existe, sinon le test réussirait à tort.
check "nginx ne peut PAS joindre la base de données" \
    "${COMPOSE[*]} exec -T nginx sh -c 'command -v nc' && ! ${COMPOSE[*]} exec -T nginx nc -z -w 2 db 5432"
check "nginx joint bien l'API (contrôle positif)" \
    "${COMPOSE[*]} exec -T nginx nc -z -w 2 api 8000"
check "L'API ne peut PAS sortir vers Internet (réseaux internal)" \
    "! ${COMPOSE[*]} exec -T api python -c \"import socket; socket.create_connection(('1.1.1.1', 443), 3)\""
check "La base de données ne peut PAS sortir vers Internet" \
    "${COMPOSE[*]} exec -T db sh -c 'command -v nc' && ! ${COMPOSE[*]} exec -T db nc -z -w 2 1.1.1.1 443"
check "Le port PostgreSQL n'est pas publié sur l'hôte" \
    "! ss -ltn | grep -q ':5432 '"
check "Conteneurs exécutés sans root (nginx, portal, api)" \
    "for s in nginx portal api; do [[ \$(${COMPOSE[*]} exec -T \$s id -u) != 0 ]] || exit 1; done"

echo
echo "Résultat : $PASS réussis, $FAIL échoués"
[[ $FAIL -eq 0 ]]
