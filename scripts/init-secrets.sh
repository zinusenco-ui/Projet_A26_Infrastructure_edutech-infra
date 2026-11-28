#!/usr/bin/env bash
# =============================================================================
#  init-secrets.sh — Génère les mots de passe de la base de données
#  (aléatoires, 32 caractères) dans docker/secrets/ et prépare docker/.env.
#  Les fichiers existants ne sont JAMAIS écrasés (sinon la BD deviendrait
#  inaccessible : le mot de passe est fixé au 1er démarrage du volume).
#  Usage : ./scripts/init-secrets.sh
# =============================================================================
set -euo pipefail
source "$(dirname "$0")/lib/common.sh"
trap_errors

require_cmd openssl
SECRETS_DIR="$REPO_ROOT/docker/secrets"
ENV_FILE="$REPO_ROOT/docker/.env"

mkdir -p "$SECRETS_DIR"
chmod 700 "$SECRETS_DIR"   # seul le propriétaire peut lister/lire le dossier

for name in db_admin_password db_api_password; do
    file="$SECRETS_DIR/$name.txt"
    if [[ -s "$file" ]]; then
        log_info "Secret $name déjà présent : conservé"
    else
        # Caractères alphanumériques uniquement (évite les soucis d'échappement)
        openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 32 > "$file"
        # 644 requis : les secrets Compose (hors Swarm) sont des montages bind et
        # doivent être lisibles par les UID des conteneurs. Le dossier 700 protège l'hôte.
        chmod 644 "$file"
        log_info "Secret $name généré"
    fi
done

if [[ ! -f "$ENV_FILE" ]]; then
    cp "$REPO_ROOT/docker/.env.example" "$ENV_FILE"
    chmod 600 "$ENV_FILE"
    log_info "Fichier docker/.env créé à partir de .env.example"
fi

log_info "Secrets prêts. Ne JAMAIS commiter docker/secrets/ ni docker/.env (déjà dans .gitignore)."
