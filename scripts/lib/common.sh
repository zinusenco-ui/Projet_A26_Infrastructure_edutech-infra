#!/usr/bin/env bash
# =============================================================================
#  Fonctions communes à tous les scripts EduTech (journalisation, erreurs)
#  Usage : source "$(dirname "$0")/lib/common.sh"
# =============================================================================

# Répertoire racine du dépôt (scripts/lib/.. /..)
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
export REPO_ROOT

SCRIPT_NAME="$(basename "$0")"
LOG_DIR="${LOG_DIR:-/var/log/edutech}"

# Journal d'audit : fichier dédié si accessible + syslog (logger), sinon console seule
_log() {
    local level="$1"; shift
    local msg="$*"
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S') [$level] [$SCRIPT_NAME] $msg"
    echo "$line" >&2
    if [[ -w "$LOG_DIR" ]]; then
        echo "$line" >> "$LOG_DIR/${SCRIPT_NAME%.sh}.log"
    fi
    command -v logger >/dev/null 2>&1 && logger -t "edutech-${SCRIPT_NAME%.sh}" -p "user.${level,,}" -- "$msg" || true
}
log_info()  { _log INFO "$@"; }
log_warn()  { _log WARNING "$@"; }
log_error() { _log ERR "$@"; }

die() {
    log_error "$*"
    exit 1
}

require_cmd() {
    local cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || die "Commande requise introuvable : $cmd"
    done
}

require_root() {
    [[ $EUID -eq 0 ]] || die "Ce script doit être exécuté avec sudo"
}

# Affiche la ligne et la commande en cas d'erreur inattendue (avec set -e)
trap_errors() {
    trap 'log_error "Échec ligne $LINENO : commande « $BASH_COMMAND » (code $?)"' ERR
}
