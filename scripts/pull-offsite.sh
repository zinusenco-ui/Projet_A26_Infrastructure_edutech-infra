#!/usr/bin/env bash
# =============================================================================
#  pull-offsite.sh — Copie hors site des sauvegardes (exécuté sur BASTION)
#
#  Modèle "pull" : le bastion (réseau de gestion) se connecte aux serveurs et
#  RÉCUPÈRE leurs archives via un compte restreint (rrsync en lecture seule).
#  Un serveur de la DMZ compromis ne peut donc ni lire ni détruire ces copies.
#  -> Règle 3-2-1 : production + copie locale chiffrée + copie sur le bastion.
#
#  Usage : sudo ./scripts/pull-offsite.sh      (planifié par cron sur bastion)
# =============================================================================
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
trap_errors
require_root
load_conf
umask 077

require_cmd rsync ssh sha256sum
: "${OFFSITE_DIR:?}" "${OFFSITE_SOURCES:?}" "${OFFSITE_SSH_KEY:?}"
RETENTION_DAYS="${OFFSITE_RETENTION_DAYS:-35}"
SSH_CMD="ssh -i $OFFSITE_SSH_KEY -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new"

exec 9>/run/lock/edutech-offsite.lock
flock -n 9 || die "Copie hors site déjà en cours"

log_info "DÉBUT — récupération hors site"
METRICS=""
FAILED=0

for entry in $OFFSITE_SOURCES; do
    name="${entry%%=*}"
    target="${entry#*=}"
    dest="$OFFSITE_DIR/$name"
    mkdir -p "$dest"
    ok=0
    # rrsync côté source restreint l'accès à /var/backups/edutech en lecture seule
    if rsync -a --timeout=300 -e "$SSH_CMD" "$target:/" "$dest/"; then
        # Vérification des empreintes de TOUTES les archives reçues
        if (cd "$dest" && find . -name '*.sha256' -print0 | xargs -0 -r -n1 sha256sum -c --quiet); then
            ok=1
            log_info "✓ $name : $(find "$dest" -name '*.gpg' | wc -l) archive(s), $(du -sh "$dest" | cut -f1)"
        else
            log_error "✗ $name : empreinte SHA-256 invalide après transfert"
        fi
    else
        log_error "✗ $name : transfert rsync impossible depuis $target"
    fi
    (( ok == 1 )) || FAILED=$((FAILED + 1))
    METRICS+="edutech_offsite_last_status{source=\"$name\"} $ok"$'\n'
done

# Rétention propre au bastion (indépendante de celle des serveurs)
find "$OFFSITE_DIR" -type f -name 'edutech-*' -mtime +"$RETENTION_DAYS" -print -delete \
    | while read -r f; do log_info "  rotation : $f supprimé"; done

write_metrics edutech_offsite.prom <<EOF
# HELP edutech_offsite_last_status 1 si la derniere copie hors site de la source a reussi.
# TYPE edutech_offsite_last_status gauge
${METRICS%$'\n'}
# HELP edutech_offsite_last_run_timestamp_seconds Derniere execution de pull-offsite.sh.
# TYPE edutech_offsite_last_run_timestamp_seconds gauge
edutech_offsite_last_run_timestamp_seconds $(date +%s)
EOF

if (( FAILED > 0 )); then
    die "FIN — $FAILED source(s) en échec"
fi
log_info "FIN — copie hors site réussie"
