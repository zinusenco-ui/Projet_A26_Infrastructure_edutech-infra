#!/usr/bin/env bash
# =============================================================================
#  test-restore.sh — Exercice de restauration automatique ("plan éprouvé")
#
#  Une sauvegarde n'existe que si sa restauration a été testée. Chaque semaine,
#  ce script prend la DERNIÈRE archive et la restaure dans un environnement
#  JETABLE, sans toucher à la production :
#    - db      : PostgreSQL temporaire SANS RÉSEAU, pg_restore, comptage
#    - volumes : vérification de l'intégrité des archives tar
#    - config  : présence de .env, des secrets et des certificats
#    - ldap    : LDIF lisible, entrée racine dc=edutech,dc=local présente
#  Résultat publié dans Prometheus (alerte Grafana si échec).
#  Usage : sudo ./scripts/test-restore.sh [archive]
# =============================================================================
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
trap_errors
require_root
load_conf

LDAP_BASE_DN="${LDAP_BASE_DN:-dc=edutech,dc=local}"
SRC="${1:-$(list_archives "$BACKUP_DIR/daily" | head -n 1)}"
[[ -n "$SRC" && -f "$SRC" ]] || die "Aucune archive à tester"

START="$(date +%s)"
STATUS=0
DRILL="edutech-restore-drill-$$"
WORK="$(mktemp -d /var/tmp/edutech-drill.XXXXXX)"

cleanup() {
    docker rm -f "$DRILL" > /dev/null 2>&1 || true
    rm -rf "$WORK"
    write_metrics edutech_restore_test.prom <<EOF
# HELP edutech_restore_test_last_status 1 si le dernier test de restauration a reussi.
# TYPE edutech_restore_test_last_status gauge
edutech_restore_test_last_status $STATUS
# HELP edutech_restore_test_last_run_timestamp_seconds Horodatage du dernier test.
# TYPE edutech_restore_test_last_run_timestamp_seconds gauge
edutech_restore_test_last_run_timestamp_seconds $(date +%s)
# HELP edutech_restore_test_duration_seconds Duree du dernier test (estimation du RTO).
# TYPE edutech_restore_test_duration_seconds gauge
edutech_restore_test_duration_seconds $(( $(date +%s) - START ))
EOF
    if [[ $STATUS -eq 1 ]]; then log_info "FIN — test de restauration RÉUSSI"; else log_error "FIN — test de restauration ÉCHOUÉ"; fi
}
trap cleanup EXIT

log_info "DÉBUT — test de restauration de $(basename "$SRC")"

if [[ -f "$SRC.sha256" ]]; then
    (cd "$(dirname "$SRC")" && sha256sum -c --quiet "$(basename "$SRC").sha256") || die "SHA-256 invalide"
fi
gpg --batch --quiet --pinentry-mode loopback --passphrase-file "$GPG_PASSPHRASE_FILE" -d "$SRC" \
    | tar xzf - -C "$WORK" || die "Déchiffrement impossible"
(cd "$WORK" && sha256sum -c --quiet checksums.sha256) || die "checksums.sha256 incohérent"
log_info "✓ Déchiffrement et empreintes"

# --- Base de données ---------------------------------------------------------
if [[ -f "$WORK/db/edutech.dump" ]]; then
    docker run -d --name "$DRILL" --network none \
        -e POSTGRES_PASSWORD=drill -e POSTGRES_DB=edutech postgres:16-alpine > /dev/null
    # Attendre la FIN de l'initialisation (le serveur redémarre une fois)
    for _ in $(seq 1 60); do
        if docker logs "$DRILL" 2>&1 | grep -q "PostgreSQL init process complete" \
           && docker exec "$DRILL" pg_isready -U postgres -q; then
            break
        fi
        sleep 2
    done
    docker exec "$DRILL" pg_isready -U postgres -q || die "PostgreSQL de test non démarré"

    docker exec -i "$DRILL" pg_restore -U postgres -d edutech --no-owner --no-privileges \
        < "$WORK/db/edutech.dump" || die "pg_restore a échoué"
    RESTORED="$(docker exec "$DRILL" psql -U postgres -d edutech -tAc 'SELECT count(*) FROM cours')"
    (( RESTORED > 0 )) || die "Base restaurée vide"
    # shellcheck disable=SC2016
    PROD="$("${COMPOSE[@]}" exec -T db sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "SELECT count(*) FROM cours"' 2>/dev/null || echo '?')"
    log_info "✓ Base : $RESTORED cours restaurés (production actuelle : $PROD)"
fi

# --- Volumes -----------------------------------------------------------------
shopt -s nullglob
for a in "$WORK"/volumes/*.tar.gz; do
    tar tzf "$a" > /dev/null || die "Archive de volume illisible : $(basename "$a")"
    log_info "✓ Volume $(basename "$a" .tar.gz) : $(tar tzf "$a" | wc -l) fichiers"
done
shopt -u nullglob

# --- Configuration -----------------------------------------------------------
if [[ -f "$WORK/config/docker-config.tar.gz" ]]; then
    LISTING="$(tar tzf "$WORK/config/docker-config.tar.gz")"
    for item in docker/.env docker/secrets/db_admin_password.txt docker/nginx/certs/edutech.key; do
        grep -qx "$item" <<< "$LISTING" || grep -qx "./$item" <<< "$LISTING" || die "Élément manquant dans la config : $item"
    done
    log_info "✓ Configuration complète (.env, secrets, certificats)"
fi

# --- LDAP --------------------------------------------------------------------
if [[ -f "$WORK/ldap/data.ldif" ]]; then
    grep -qi "^dn: $LDAP_BASE_DN\$" "$WORK/ldap/data.ldif" || die "Entrée racine $LDAP_BASE_DN absente du LDIF"
    log_info "✓ Annuaire : $(grep -c '^dn: ' "$WORK/ldap/data.ldif") entrées"
fi

STATUS=1
