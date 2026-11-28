#!/usr/bin/env bash
# =============================================================================
#  install-backup.sh — Mise en place du PRA sur un hôte
#
#  Usage : sudo ./scripts/install-backup.sh <rôle> [clé-publique-du-bastion]
#    web      srv-web   : sauvegarde db + volumes + config, maintenance, test hebdo
#    ldap     srv-infra : sauvegarde de l'annuaire OpenLDAP
#    offsite  bastion   : récupération hors site des archives des deux serveurs
#
#  Exemple sur srv-web :
#    sudo ./scripts/install-backup.sh web "ssh-ed25519 AAAA... edutech-offsite@bastion"
# =============================================================================
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
trap_errors
require_root

ROLE="${1:-}"
OFFSITE_PUBKEY="${2:-}"
[[ "$ROLE" =~ ^(web|ldap|offsite)$ ]] || die "Usage : sudo $0 <web|ldap|offsite> [clé-publique-du-bastion]"

ETC=/etc/edutech
CONF_FILE="$ETC/backup.conf"
BACKUP_USER=edutech-backup
BASTION_IP=10.10.99.10

log_info "Installation du PRA — rôle : $ROLE"

# --- Paquets nécessaires ------------------------------------------------------
apt-get install -y -q gnupg rsync openssh-client logrotate > /dev/null

# --- Dossiers ---------------------------------------------------------------
install -d -m 750 "$ETC" "$LOG_DIR"
install -d -m 755 "$TEXTFILE_DIR"           # lu par Node Exporter (Pilier 5)

# --- Configuration ------------------------------------------------------------
if [[ ! -f "$CONF_FILE" ]]; then
    install -m 640 "$REPO_ROOT/config/backup.conf.example" "$CONF_FILE"
    case "$ROLE" in
        web)  sed -i 's/^BACKUP_COMPONENTS=.*/BACKUP_COMPONENTS="db volumes config"/' "$CONF_FILE" ;;
        ldap) sed -i 's/^BACKUP_COMPONENTS=.*/BACKUP_COMPONENTS="ldap"/' "$CONF_FILE" ;;
    esac
    log_info "Configuration installée : $CONF_FILE"
else
    log_info "Configuration existante conservée : $CONF_FILE"
fi
# shellcheck source=/dev/null
source "$CONF_FILE"

if [[ "$ROLE" == "web" || "$ROLE" == "ldap" ]]; then
    # --- Phrase de passe de chiffrement (générée une seule fois) -------------
    if [[ ! -s "$GPG_PASSPHRASE_FILE" ]]; then
        (umask 077; openssl rand -base64 48 > "$GPG_PASSPHRASE_FILE")
        log_warn "Phrase de passe GPG générée dans $GPG_PASSPHRASE_FILE"
        log_warn "COPIEZ-LA HORS LIGNE MAINTENANT (gestionnaire de mots de passe) : sans elle, aucune restauration possible."
    fi
    chmod 600 "$GPG_PASSPHRASE_FILE"

    # --- Compte de récupération en lecture seule pour le bastion -------------
    if ! id "$BACKUP_USER" > /dev/null 2>&1; then
        useradd --system --create-home --shell /bin/sh "$BACKUP_USER"
        passwd -l "$BACKUP_USER" > /dev/null       # aucune connexion par mot de passe
        log_info "Compte système $BACKUP_USER créé (mot de passe verrouillé)"
    fi
    install -d -m 750 -o root -g "$BACKUP_USER" "$BACKUP_DIR" "$BACKUP_DIR/daily" "$BACKUP_DIR/weekly"

    if [[ -n "$OFFSITE_PUBKEY" ]]; then
        [[ -x /usr/bin/rrsync ]] || die "/usr/bin/rrsync introuvable (paquet rsync)"
        HOME_DIR="$(getent passwd "$BACKUP_USER" | cut -d: -f6)"
        install -d -m 700 -o "$BACKUP_USER" -g "$BACKUP_USER" "$HOME_DIR/.ssh"
        # Clé limitée : IP du bastion seulement, lecture seule, aucun shell/tunnel
        echo "from=\"$BASTION_IP\",restrict,command=\"/usr/bin/rrsync -ro $BACKUP_DIR\" $OFFSITE_PUBKEY" \
            > "$HOME_DIR/.ssh/authorized_keys"
        chown "$BACKUP_USER:$BACKUP_USER" "$HOME_DIR/.ssh/authorized_keys"
        chmod 600 "$HOME_DIR/.ssh/authorized_keys"
        log_info "Clé du bastion autorisée (rrsync en lecture seule, depuis $BASTION_IP uniquement)"
    fi
fi

if [[ "$ROLE" == "offsite" ]]; then
    install -d -m 700 "$OFFSITE_DIR"
    if [[ ! -f "$OFFSITE_SSH_KEY" ]]; then
        ssh-keygen -q -t ed25519 -N "" -C "edutech-offsite@$(hostname -s)" -f "$OFFSITE_SSH_KEY"
        log_info "Clé SSH de récupération générée"
    fi
    log_info "Clé publique à fournir à install-backup.sh sur srv-web et srv-infra :"
    cat "$OFFSITE_SSH_KEY.pub"
fi

# --- Planification cron -----------------------------------------------------------
sed "s#@REPO_ROOT@#$REPO_ROOT#g" "$REPO_ROOT/config/cron/edutech-$ROLE" > /etc/cron.d/edutech
chmod 644 /etc/cron.d/edutech
log_info "Tâches planifiées installées dans /etc/cron.d/edutech"

# --- Rotation des journaux ---------------------------------------------------------
install -m 644 "$REPO_ROOT/config/logrotate/edutech" /etc/logrotate.d/edutech
logrotate -d /etc/logrotate.d/edutech > /dev/null 2>&1 || die "Configuration logrotate invalide"
log_info "Rotation des journaux configurée (/etc/logrotate.d/edutech)"

log_info "Installation terminée. Premier test : sudo $REPO_ROOT/scripts/$([[ $ROLE == offsite ]] && echo pull-offsite.sh || echo backup.sh)"
