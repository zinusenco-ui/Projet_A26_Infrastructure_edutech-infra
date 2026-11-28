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

# --- Métriques pour Prometheus (collecteur "textfile" de Node Exporter) ---------
TEXTFILE_DIR="${TEXTFILE_DIR:-/var/lib/node_exporter/textfile}"

# write_metrics <fichier.prom> : contenu lu sur l'entrée standard.
# Écriture atomique (fichier temporaire puis mv) pour que Node Exporter ne lise
# jamais un fichier à moitié écrit. Sans effet si le dossier n'existe pas.
write_metrics() {
    local file="$1" tmp
    [[ -d "$TEXTFILE_DIR" && -w "$TEXTFILE_DIR" ]] || { cat >/dev/null; return 0; }
    tmp="$(mktemp "$TEXTFILE_DIR/.${file}.XXXXXX")"
    cat > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$TEXTFILE_DIR/$file"
}

# read_metric <fichier.prom> <nom_metrique> : valeur précédente (ou vide)
read_metric() {
    awk -v m="$2" '$1 == m { print $2 }' "$TEXTFILE_DIR/$1" 2>/dev/null || true
}

# load_conf : charge /etc/edutech/backup.conf (ou $EDUTECH_CONF)
load_conf() {
    CONF="${EDUTECH_CONF:-/etc/edutech/backup.conf}"
    [[ -r "$CONF" ]] || die "Configuration introuvable : $CONF (lancer scripts/install-backup.sh)"
    # shellcheck source=/dev/null
    source "$CONF"
}

# Commande docker compose de la pile applicative
COMPOSE=(docker compose -f "$REPO_ROOT/docker/docker-compose.yml")

# wait_healthy <service> <délai_s> : attend que le healthcheck soit "healthy"
wait_healthy() {
    local svc="$1" timeout="${2:-90}" id status elapsed=0
    while (( elapsed < timeout )); do
        id="$("${COMPOSE[@]}" ps -q "$svc" 2>/dev/null || true)"
        if [[ -n "$id" ]]; then
            status="$(docker inspect -f '{{.State.Health.Status}}' "$id" 2>/dev/null || true)"
            [[ "$status" == "healthy" ]] && return 0
        fi
        sleep 2; elapsed=$((elapsed + 2))
    done
    return 1
}

# Liste les archives chiffrées d'un dossier, de la plus récente à la plus ancienne
list_archives() {
    find "$1" -maxdepth 1 -type f -name 'edutech-*.tar.gz.gpg' -printf '%T@ %p\n' 2>/dev/null \
        | sort -rn | cut -d' ' -f2-
}
