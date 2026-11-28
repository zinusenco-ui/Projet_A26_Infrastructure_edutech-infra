#!/usr/bin/env bash
# =============================================================================
#  maintenance.sh — Maintenance quotidienne (Pilier 4)
#    - espace disque (alerte au-delà de DISK_WARN_PCT %)
#    - état des conteneurs de la pile (unhealthy / arrêtés)
#    - nettoyage Docker (images orphelines, cache de build > 7 jours)
#    - expiration du certificat TLS (< 30 jours)
#    - mises à jour système en attente (dont sécurité)
#    - purge du journal systemd (> 30 jours)
#  Les journaux /var/log/edutech/*.log sont tournés par logrotate.
#  Code de sortie : 0 si aucun avertissement, 1 sinon.
#  Usage : sudo ./scripts/maintenance.sh
# =============================================================================
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
trap_errors
require_root

DISK_WARN_PCT="${DISK_WARN_PCT:-85}"
CERT_WARN_DAYS="${CERT_WARN_DAYS:-30}"
CERT="$REPO_ROOT/docker/nginx/certs/edutech.crt"
WARNINGS=0
warn() { log_warn "$*"; WARNINGS=$((WARNINGS + 1)); }

log_info "DÉBUT — maintenance"

# --- 1. Espace disque ---------------------------------------------------------
while read -r usage mount; do
    pct="${usage%\%}"
    if (( pct >= DISK_WARN_PCT )); then warn "Disque $mount utilisé à $usage"; else log_info "Disque $mount : $usage"; fi
done < <(df -P -x tmpfs -x devtmpfs -x overlay -x squashfs | awk 'NR > 1 { print $5, $6 }')

# --- 2-3. Docker ---------------------------------------------------------------
CERT_DAYS=-1
if command -v docker > /dev/null 2>&1; then
    while read -r name status; do
        case "$status" in
            *unhealthy*|Exited*|Dead*|Restarting*) warn "Conteneur $name : $status" ;;
        esac
    done < <(docker ps -a --filter label=com.docker.compose.project=edutech --format '{{.Names}} {{.Status}}')

    reclaimed="$(docker image prune -f 2>/dev/null | tail -n 1)"
    log_info "Images orphelines supprimées — $reclaimed"
    docker builder prune -f --filter until=168h > /dev/null 2>&1 || true
fi

# --- 4. Certificat TLS ----------------------------------------------------------
if [[ -f "$CERT" ]]; then
    end="$(date -d "$(openssl x509 -in "$CERT" -noout -enddate | cut -d= -f2)" +%s)"
    CERT_DAYS=$(( (end - $(date +%s)) / 86400 ))
    if (( CERT_DAYS < CERT_WARN_DAYS )); then
        warn "Certificat TLS expirant dans $CERT_DAYS jours : lancer scripts/gen-certs.sh --force"
    else
        log_info "Certificat TLS valide encore $CERT_DAYS jours"
    fi
fi

# --- 5. Mises à jour en attente ----------------------------------------------------
UPDATES=0; SEC_UPDATES=0
if command -v apt-get > /dev/null 2>&1; then
    apt-get update -qq > /dev/null 2>&1 || warn "apt-get update a échoué (réseau ?)"
    SIM="$(apt-get -s -o Debug::NoLocking=1 upgrade 2>/dev/null | grep '^Inst ' || true)"
    UPDATES="$(grep -c . <<< "$SIM" || true)"
    SEC_UPDATES="$(grep -ci security <<< "$SIM" || true)"
    if (( SEC_UPDATES > 0 )); then warn "$SEC_UPDATES mise(s) à jour de SÉCURITÉ en attente ($UPDATES au total)"; else log_info "$UPDATES mise(s) à jour en attente"; fi
fi
[[ -f /var/run/reboot-required ]] && warn "Redémarrage requis (/var/run/reboot-required)"

# --- 6. Journal systemd ---------------------------------------------------------------
journalctl --vacuum-time=30d > /dev/null 2>&1 || true

write_metrics edutech_maintenance.prom <<EOF
# HELP edutech_maintenance_last_run_timestamp_seconds Derniere execution de maintenance.sh.
# TYPE edutech_maintenance_last_run_timestamp_seconds gauge
edutech_maintenance_last_run_timestamp_seconds $(date +%s)
# HELP edutech_maintenance_warnings Nombre d'avertissements a la derniere execution.
# TYPE edutech_maintenance_warnings gauge
edutech_maintenance_warnings $WARNINGS
# HELP edutech_tls_cert_days_remaining Jours avant expiration du certificat TLS (-1 si absent).
# TYPE edutech_tls_cert_days_remaining gauge
edutech_tls_cert_days_remaining $CERT_DAYS
# HELP edutech_apt_updates_pending Mises a jour en attente.
# TYPE edutech_apt_updates_pending gauge
edutech_apt_updates_pending{type="all"} $UPDATES
edutech_apt_updates_pending{type="security"} $SEC_UPDATES
EOF

log_info "FIN — maintenance terminée ($WARNINGS avertissement(s))"
if (( WARNINGS > 0 )); then exit 1; fi
