#!/usr/bin/env bash
# =============================================================================
#  backup.sh — Sauvegarde automatique chiffrée (Pilier 4 — PRA)
#
#  Selon BACKUP_COMPONENTS (/etc/edutech/backup.conf) :
#    db       pg_dump (format custom) + rôles PostgreSQL
#    volumes  archive des volumes Docker
#    config   docker/.env, secrets et certificats (+ commit Git déployé)
#    ldap     slapcat de la configuration (cn=config) et des données
#
#  Étapes : verrou -> contrôles -> collecte -> empreintes -> archive tar.gz
#           chiffrée GPG AES-256 -> SHA-256 -> test de déchiffrement ->
#           rotation 7 j / 4 sem. -> métriques Prometheus -> journal d'audit
#
#  Codes de sortie : 0 succès, 1 échec ou sauvegarde partielle
#  Usage : sudo ./scripts/backup.sh     (planifié par /etc/cron.d/edutech)
# =============================================================================
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
trap_errors
require_root
load_conf
umask 077

: "${BACKUP_DIR:?}" "${GPG_PASSPHRASE_FILE:?}" "${BACKUP_COMPONENTS:?}"
RETENTION_DAILY="${RETENTION_DAILY:-7}"
RETENTION_WEEKLY="${RETENTION_WEEKLY:-4}"
WEEKLY_DAY="${WEEKLY_DAY:-7}"
MIN_FREE_MB="${MIN_FREE_MB:-1024}"
HELPER_IMAGE="${HELPER_IMAGE:-alpine:3.20}"
BACKUP_GROUP="${BACKUP_GROUP:-edutech-backup}"

has_component() { [[ " $BACKUP_COMPONENTS " == *" $1 "* ]]; }

# --- Contrôles préalables ---------------------------------------------------
require_cmd gpg tar gzip sha256sum flock df
if has_component db || has_component volumes; then require_cmd docker; fi
if has_component ldap; then require_cmd slapcat; fi
[[ -r "$GPG_PASSPHRASE_FILE" ]] || die "Phrase de passe GPG illisible : $GPG_PASSPHRASE_FILE"

DAILY_DIR="$BACKUP_DIR/daily"
WEEKLY_DIR="$BACKUP_DIR/weekly"
mkdir -p "$DAILY_DIR" "$WEEKLY_DIR"

# Une seule sauvegarde à la fois (verrou non bloquant)
exec 9>/run/lock/edutech-backup.lock
flock -n 9 || die "Une sauvegarde est déjà en cours"

FREE_MB="$(df -Pm "$BACKUP_DIR" | awk 'NR == 2 { print $4 }')"
(( FREE_MB >= MIN_FREE_MB )) || die "Espace insuffisant dans $BACKUP_DIR : ${FREE_MB} Mo libres (minimum ${MIN_FREE_MB} Mo)"

START="$(date +%s)"
HOST="$(hostname -s)"
NAME="edutech-${HOST}-$(date +%Y%m%d-%H%M%S)"
ARCHIVE="$DAILY_DIR/$NAME.tar.gz.gpg"
WORK="$(mktemp -d /var/tmp/edutech-backup.XXXXXX)"
ERRORS=0
STATUS=0   # passe à 1 uniquement si TOUT a réussi

# --- À la sortie (succès ou échec) : nettoyage + métriques ------------------
on_exit() {
    local rc=$? now last_ok size=0
    rm -rf "$WORK"
    now="$(date +%s)"
    last_ok="$(read_metric edutech_backup.prom edutech_backup_last_success_timestamp_seconds)"
    [[ $STATUS -eq 1 ]] && last_ok="$now"
    [[ -f "$ARCHIVE" ]] && size="$(stat -c %s "$ARCHIVE")"
    write_metrics edutech_backup.prom <<EOF
# HELP edutech_backup_last_status 1 si la derniere sauvegarde a entierement reussi, 0 sinon.
# TYPE edutech_backup_last_status gauge
edutech_backup_last_status $STATUS
# HELP edutech_backup_last_run_timestamp_seconds Horodatage de la derniere execution.
# TYPE edutech_backup_last_run_timestamp_seconds gauge
edutech_backup_last_run_timestamp_seconds $now
# HELP edutech_backup_last_success_timestamp_seconds Horodatage de la derniere sauvegarde reussie.
# TYPE edutech_backup_last_success_timestamp_seconds gauge
edutech_backup_last_success_timestamp_seconds ${last_ok:-0}
# HELP edutech_backup_duration_seconds Duree de la derniere sauvegarde.
# TYPE edutech_backup_duration_seconds gauge
edutech_backup_duration_seconds $((now - START))
# HELP edutech_backup_size_bytes Taille de la derniere archive chiffree.
# TYPE edutech_backup_size_bytes gauge
edutech_backup_size_bytes $size
# HELP edutech_backup_errors Nombre d'etapes en echec lors de la derniere execution.
# TYPE edutech_backup_errors gauge
edutech_backup_errors $ERRORS
EOF
    if [[ $STATUS -eq 1 ]]; then
        log_info "FIN — sauvegarde réussie en $((now - START)) s"
    else
        log_error "FIN — sauvegarde en ÉCHEC ou PARTIELLE (code $rc, $ERRORS étape(s) en erreur)"
    fi
}
trap on_exit EXIT

# Exécute une étape sans interrompre les suivantes ; comptabilise les échecs.
# NB : dans une fonction appelée par "if", set -e est inactif -> chaque
#      commande critique est suivie de "|| return 1".
run_step() {
    local label="$1"; shift
    log_info "→ $label"
    if "$@"; then
        log_info "✓ $label"
    else
        log_error "✗ $label"
        ERRORS=$((ERRORS + 1))
    fi
}

# --- Étapes de collecte -----------------------------------------------------
backup_db() {
    mkdir -p "$WORK/db"
    # shellcheck disable=SC2016  # variables développées DANS le conteneur
    "${COMPOSE[@]}" exec -T db sh -c 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --format=custom --compress=6' \
        > "$WORK/db/edutech.dump" || return 1
    # shellcheck disable=SC2016
    "${COMPOSE[@]}" exec -T db sh -c 'pg_dumpall -U "$POSTGRES_USER" --globals-only' \
        > "$WORK/db/globals.sql" || return 1
    # Le dump doit être relisible (lecture de sa table des matières)
    "${COMPOSE[@]}" exec -T db pg_restore --list < "$WORK/db/edutech.dump" > /dev/null || return 1
    log_info "  dump PostgreSQL : $(du -h "$WORK/db/edutech.dump" | cut -f1)"
}

backup_volumes() {
    local vol
    mkdir -p "$WORK/volumes"
    for vol in ${DOCKER_VOLUMES:-}; do
        if ! docker volume inspect "$vol" > /dev/null 2>&1; then
            log_warn "  volume $vol introuvable : ignoré"
            continue
        fi
        # Conteneur jetable, sans réseau, volume monté en lecture seule
        docker run --rm --network none -v "$vol":/data:ro "$HELPER_IMAGE" \
            tar czf - -C /data . > "$WORK/volumes/$vol.tar.gz" || return 1
        log_info "  volume $vol : $(du -h "$WORK/volumes/$vol.tar.gz" | cut -f1)"
    done
}

backup_config() {
    mkdir -p "$WORK/config"
    tar czf "$WORK/config/docker-config.tar.gz" -C "$REPO_ROOT" \
        docker/.env docker/secrets docker/nginx/certs || return 1
    git -c safe.directory="$REPO_ROOT" -C "$REPO_ROOT" rev-parse HEAD \
        > "$WORK/config/git-commit.txt" 2>/dev/null || echo "inconnu" > "$WORK/config/git-commit.txt"
}

backup_ldap() {
    local entries
    mkdir -p "$WORK/ldap"
    # slapcat est sûr pendant que slapd tourne avec le backend MDB
    slapcat -n 0 > "$WORK/ldap/config.ldif" || return 1
    slapcat -n 1 > "$WORK/ldap/data.ldif" || return 1
    entries="$(grep -c '^dn: ' "$WORK/ldap/data.ldif")" || return 1
    log_info "  annuaire LDAP : $entries entrées"
}

# --- Empaquetage chiffré ----------------------------------------------------
package() {
    # Empreintes de chaque fichier (vérifiées à la restauration)
    (cd "$WORK" && find . -type f ! -name checksums.sha256 -print0 | sort -z | xargs -0 -r sha256sum) \
        > "$WORK/checksums.sha256" || return 1
    cat > "$WORK/info.txt" <<EOF
Archive     : $NAME
Hôte        : $HOST
Date        : $(date -Iseconds)
Composants  : $BACKUP_COMPONENTS
Étapes KO   : $ERRORS
EOF

    tar -C "$WORK" -czf - . \
        | gpg --batch --yes --quiet --pinentry-mode loopback --passphrase-file "$GPG_PASSPHRASE_FILE" \
              --symmetric --cipher-algo AES256 --s2k-digest-algo SHA512 --compress-algo none \
              -o "$ARCHIVE" \
        || { rm -f "$ARCHIVE"; return 1; }

    (cd "$DAILY_DIR" && sha256sum "$NAME.tar.gz.gpg" > "$NAME.tar.gz.gpg.sha256") || return 1

    # Test réel : l'archive se déchiffre et se décompresse entièrement
    gpg --batch --quiet --pinentry-mode loopback --passphrase-file "$GPG_PASSPHRASE_FILE" \
        -d "$ARCHIVE" | tar tzf - > /dev/null || return 1

    # Lecture autorisée au compte de récupération du bastion (si présent)
    if getent group "$BACKUP_GROUP" > /dev/null; then
        chgrp "$BACKUP_GROUP" "$ARCHIVE" "$ARCHIVE.sha256" && chmod 640 "$ARCHIVE" "$ARCHIVE.sha256"
    fi
    log_info "  archive : $ARCHIVE ($(du -h "$ARCHIVE" | cut -f1))"
}

# prune_keep <dossier> <nombre> : conserve les N archives les plus récentes
prune_keep() {
    local dir="$1" keep="$2" f
    local -a files
    mapfile -t files < <(list_archives "$dir")
    for f in "${files[@]:keep}"; do
        rm -f -- "$f" "$f.sha256"
        log_info "  rotation : suppression de $(basename "$f")"
    done
}

rotate() {
    if [[ "$(date +%u)" -eq "$WEEKLY_DAY" ]]; then
        ln -f "$ARCHIVE" "$WEEKLY_DIR/" && ln -f "$ARCHIVE.sha256" "$WEEKLY_DIR/"   # lien physique : 0 octet de plus
        log_info "  copie hebdomadaire créée"
    fi
    prune_keep "$DAILY_DIR" "$RETENTION_DAILY"
    prune_keep "$WEEKLY_DIR" "$RETENTION_WEEKLY"
}

# --- Programme principal ----------------------------------------------------
log_info "DÉBUT — sauvegarde $NAME (composants : $BACKUP_COMPONENTS)"

if has_component db;      then run_step "Base de données PostgreSQL" backup_db; fi
if has_component volumes; then run_step "Volumes Docker"             backup_volumes; fi
if has_component config;  then run_step "Configuration et secrets"   backup_config; fi
if has_component ldap;    then run_step "Annuaire OpenLDAP"          backup_ldap; fi

package || die "Échec du chiffrement ou de la vérification de l'archive"
rotate

if (( ERRORS == 0 )); then
    STATUS=1
else
    exit 1   # archive conservée mais signalée partielle (alerte Grafana)
fi
