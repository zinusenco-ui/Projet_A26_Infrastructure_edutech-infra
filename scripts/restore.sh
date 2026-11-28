#!/usr/bin/env bash
# =============================================================================
#  restore.sh — Restauration après incident (Pilier 4 — PRA)
#
#  Usage :
#    sudo ./scripts/restore.sh --list
#    sudo ./scripts/restore.sh latest                       # tout ce que contient l'archive
#    sudo ./scripts/restore.sh <archive.tar.gz.gpg> --only db
#    sudo ./scripts/restore.sh latest --only ldap --yes      # sans confirmation
#
#  Composants : config | volumes | db | ldap   (ordre appliqué pour "tout")
#  Chaque étape destructive demande confirmation (taper « oui »), sauf --yes.
# =============================================================================
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
trap_errors
require_root
load_conf
umask 077

HELPER_IMAGE="${HELPER_IMAGE:-alpine:3.20}"

usage() {
    sed -n '4,12p' "$0" | sed 's/^#  \{0,1\}//'
    exit 2
}

LIST=false; YES=false; ONLY=""; SRC=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --list) LIST=true ;;
        --yes)  YES=true ;;
        --only) ONLY="${2:-}"; shift ;;
        -h|--help) usage ;;
        -*) die "Option inconnue : $1" ;;
        *)  SRC="$1" ;;
    esac
    shift
done
[[ -z "$ONLY" || "$ONLY" =~ ^(config|volumes|db|ldap)$ ]] || die "Composant invalide : $ONLY"

# --- Liste des archives -----------------------------------------------------
if $LIST; then
    for d in daily weekly; do
        echo "== $BACKUP_DIR/$d =="
        list_archives "$BACKUP_DIR/$d" | while read -r f; do
            printf '  %-55s %6s  %s\n' "$(basename "$f")" "$(du -h "$f" | cut -f1)" "$(date -r "$f" '+%Y-%m-%d %H:%M')"
        done
    done
    exit 0
fi

[[ -n "$SRC" ]] || usage
if [[ "$SRC" == "latest" ]]; then
    SRC="$(list_archives "$BACKUP_DIR/daily" | head -n 1)"
    [[ -n "$SRC" ]] || die "Aucune archive dans $BACKUP_DIR/daily"
fi
[[ -f "$SRC" ]] || die "Archive introuvable : $SRC"
SRC="$(readlink -f "$SRC")"

confirm() {
    $YES && return 0
    local answer
    read -r -p "$1 Taper « oui » pour continuer : " answer
    [[ "$answer" == "oui" ]]
}
wants() { [[ -z "$ONLY" || "$ONLY" == "$1" ]]; }

START="$(date +%s)"
log_info "DÉBUT — restauration depuis $(basename "$SRC") (composant : ${ONLY:-tous})"

# --- 1. Intégrité de l'archive ----------------------------------------------
if [[ -f "$SRC.sha256" ]]; then
    (cd "$(dirname "$SRC")" && sha256sum -c --quiet "$(basename "$SRC").sha256") \
        || die "Empreinte SHA-256 invalide : archive corrompue ou altérée"
    log_info "Empreinte SHA-256 de l'archive vérifiée"
else
    log_warn "Pas de fichier .sha256 : intégrité de l'archive non vérifiable"
fi

# --- 2. Déchiffrement dans un dossier temporaire ----------------------------
WORK="$(mktemp -d /var/tmp/edutech-restore.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

gpg --batch --quiet --pinentry-mode loopback --passphrase-file "$GPG_PASSPHRASE_FILE" -d "$SRC" \
    | tar xzf - -C "$WORK" \
    || die "Déchiffrement impossible (mauvaise phrase de passe ou archive endommagée)"
(cd "$WORK" && sha256sum -c --quiet checksums.sha256) || die "Contenu de l'archive incohérent (checksums.sha256)"
log_info "Archive déchiffrée et contenu vérifié"
sed 's/^/    /' "$WORK/info.txt" >&2

# --- 3. Restaurations par composant -----------------------------------------
restore_config() {
    local f="$WORK/config/docker-config.tar.gz"
    [[ -f "$f" ]] || return 0
    confirm "Remplacer docker/.env, les secrets et les certificats ?" || { log_warn "Configuration : ignorée"; return 0; }
    tar xzf "$f" -C "$REPO_ROOT"   # root : propriétaires et droits d'origine conservés
    log_info "Configuration restaurée (commit Git sauvegardé : $(cat "$WORK/config/git-commit.txt"))"
}

restore_volumes() {
    local a vol
    local -a archives
    shopt -s nullglob
    archives=("$WORK"/volumes/*.tar.gz)
    shopt -u nullglob
    (( ${#archives[@]} )) || return 0
    confirm "Arrêter la pile et REMPLACER le contenu des volumes Docker ?" || { log_warn "Volumes : ignorés"; return 0; }
    "${COMPOSE[@]}" stop
    "${COMPOSE[@]}" up --no-start --no-recreate          # recrée volumes/réseaux s'ils ont disparu
    for a in "${archives[@]}"; do
        vol="$(basename "$a" .tar.gz)"
        docker run --rm -i --network none -v "$vol":/data "$HELPER_IMAGE" \
            sh -c 'find /data -mindepth 1 -delete && tar xzf - -C /data' < "$a"
        log_info "Volume $vol restauré"
    done
    "${COMPOSE[@]}" up -d --no-recreate
    wait_healthy db 120 || die "La base ne redevient pas saine après restauration du volume"
}

restore_db() {
    local dump="$WORK/db/edutech.dump" count
    [[ -f "$dump" ]] || return 0
    confirm "ÉCRASER le contenu actuel de la base PostgreSQL ?" || { log_warn "Base de données : ignorée"; return 0; }
    "${COMPOSE[@]}" up -d --no-recreate db
    wait_healthy db 120 || die "Le conteneur db n'est pas sain"
    "${COMPOSE[@]}" stop api               # coupe les connexions applicatives
    # shellcheck disable=SC2016
    if ! "${COMPOSE[@]}" exec -T db sh -c \
        'pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists --single-transaction' < "$dump"; then
        "${COMPOSE[@]}" start api
        die "pg_restore a échoué : transaction annulée, base inchangée"
    fi
    "${COMPOSE[@]}" up -d --no-recreate
    # shellcheck disable=SC2016
    count="$("${COMPOSE[@]}" exec -T db sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "SELECT count(*) FROM cours"')"
    log_info "Base restaurée : $count cours présents"
}

restore_ldap() {
    local ldif="$WORK/ldap/data.ldif" db_dir="${LDAP_DB_DIR:-/var/lib/ldap}" saved count
    [[ -f "$ldif" ]] || return 0
    require_cmd slapadd slapcat systemctl
    confirm "Arrêter slapd et REMPLACER l'annuaire LDAP ?" || { log_warn "LDAP : ignoré"; return 0; }
    saved="$db_dir.avant-restauration.$(date +%Y%m%d-%H%M%S)"
    systemctl stop slapd
    cp -a "$db_dir" "$saved"                # filet de sécurité
    find "$db_dir" -mindepth 1 -delete
    if slapadd -q -n 1 -l "$ldif"; then
        chown -R openldap:openldap "$db_dir"
        systemctl start slapd
        count="$(slapcat -n 1 | grep -c '^dn: ')"
        log_info "Annuaire restauré : $count entrées (ancienne base conservée dans $saved)"
    else
        log_error "slapadd a échoué : retour à l'état précédent"
        find "$db_dir" -mindepth 1 -delete
        cp -a "$saved"/. "$db_dir"/
        systemctl start slapd
        die "Restauration LDAP annulée"
    fi
}

# "if" plutôt que "&&" : une fonction appelée dans une liste && perd set -e.
if wants config;  then restore_config;  fi
if wants volumes; then restore_volumes; fi
if wants db;      then restore_db;      fi
if wants ldap;    then restore_ldap;    fi

log_info "FIN — restauration terminée en $(( $(date +%s) - START )) s (durée = RTO mesuré)"
