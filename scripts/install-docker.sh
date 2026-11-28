#!/usr/bin/env bash
# =============================================================================
#  install-docker.sh — Installation de Docker Engine + Compose sur srv-web
#  (Ubuntu Server 24.04) depuis le dépôt officiel Docker, avec durcissement
#  du démon (docker/daemon.json).
#  Usage : sudo ./scripts/install-docker.sh <utilisateur-admin>
# =============================================================================
set -euo pipefail
source "$(dirname "$0")/lib/common.sh"
trap_errors
require_root

ADMIN_USER="${1:-${SUDO_USER:-}}"
[[ -n "$ADMIN_USER" ]] || die "Usage : sudo $0 <utilisateur-admin>"
id "$ADMIN_USER" >/dev/null 2>&1 || die "Utilisateur inexistant : $ADMIN_USER"

mkdir -p "$LOG_DIR" && chmod 750 "$LOG_DIR"

. /etc/os-release
[[ "$ID" == "ubuntu" ]] || die "Distribution non prise en charge : $ID (Ubuntu attendu)"

if command -v docker >/dev/null 2>&1; then
    log_info "Docker déjà installé : $(docker --version)"
else
    log_info "Ajout du dépôt officiel Docker"
    apt-get update -q
    apt-get install -y -q ca-certificates curl gnupg
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
        > /etc/apt/sources.list.d/docker.list

    log_info "Installation de Docker Engine et du plugin Compose"
    apt-get update -q
    apt-get install -y -q docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi

# Configuration durcie du démon (journaux limités, no-new-privileges, icc désactivé…)
if ! cmp -s "$REPO_ROOT/docker/daemon.json" /etc/docker/daemon.json 2>/dev/null; then
    [[ -f /etc/docker/daemon.json ]] && cp /etc/docker/daemon.json "/etc/docker/daemon.json.bak.$(date +%s)"
    install -m 0644 "$REPO_ROOT/docker/daemon.json" /etc/docker/daemon.json
    log_info "daemon.json appliqué, redémarrage de Docker"
    systemctl restart docker
fi
systemctl enable --now docker >/dev/null

# Membre du groupe docker = équivalent root : réservé à l'administrateur
usermod -aG docker "$ADMIN_USER"
log_info "$ADMIN_USER ajouté au groupe docker (se reconnecter pour l'appliquer)"

docker version --format 'Docker {{.Server.Version}}' | while read -r l; do log_info "$l"; done
docker compose version | while read -r l; do log_info "$l"; done
log_info "Installation terminée"
