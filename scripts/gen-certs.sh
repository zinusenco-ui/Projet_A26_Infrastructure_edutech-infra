#!/usr/bin/env bash
# =============================================================================
#  gen-certs.sh — Autorité de certification interne EduTech + certificat serveur
#
#  Produit dans docker/nginx/certs/ :
#    ca.crt / ca.key           Autorité racine "EduTech Campus Root CA" (ECDSA P-384, 10 ans)
#    edutech.crt / edutech.key Certificat serveur (ECDSA P-256, 825 jours)
#                              SAN : portail.edutech.local, api.edutech.local
#
#  ca.crt doit ensuite être importé sur les postes clients pour un HTTPS "vert".
#  Usage : sudo ./scripts/gen-certs.sh [--force]
# =============================================================================
set -euo pipefail
source "$(dirname "$0")/lib/common.sh"
trap_errors

CERT_DIR="$REPO_ROOT/docker/nginx/certs"
DOMAINS=("portail.edutech.local" "api.edutech.local")
NGINX_UID=101   # utilisateur de l'image nginx-unprivileged

FORCE=false
[[ "${1:-}" == "--force" ]] && FORCE=true

require_cmd openssl
mkdir -p "$CERT_DIR"
cd "$CERT_DIR"

if [[ -f edutech.crt && $FORCE == false ]]; then
    log_warn "Certificat déjà présent (utiliser --force pour régénérer)"
    openssl x509 -in edutech.crt -noout -subject -enddate
    exit 0
fi

# --- 1. Autorité de certification racine (conservée si elle existe déjà) ---
if [[ ! -f ca.key ]]; then
    log_info "Création de l'autorité de certification racine"
    openssl ecparam -name secp384r1 -genkey -noout -out ca.key
    chmod 600 ca.key
    openssl req -x509 -new -key ca.key -sha384 -days 3650 \
        -subj "/C=CA/ST=Quebec/L=Salaberry-de-Valleyfield/O=EduTech Campus Inc./CN=EduTech Campus Root CA" \
        -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" \
        -out ca.crt
fi

# --- 2. Clé et demande de signature du serveur ---
log_info "Création du certificat serveur pour : ${DOMAINS[*]}"
openssl ecparam -name prime256v1 -genkey -noout -out edutech.key
SAN="$(printf 'DNS:%s,' "${DOMAINS[@]}")"
SAN="${SAN%,}"

openssl req -new -key edutech.key -sha256 \
    -subj "/C=CA/ST=Quebec/O=EduTech Campus Inc./CN=${DOMAINS[0]}" \
    -out edutech.csr

# --- 3. Signature par la CA avec les extensions d'un certificat serveur ---
cat > edutech.ext <<EOF
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=serverAuth
subjectAltName=$SAN
EOF

openssl x509 -req -in edutech.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
    -days 825 -sha256 -extfile edutech.ext -out edutech.crt
rm -f edutech.csr edutech.ext

# --- 4. Permissions : clé privée lisible UNIQUEMENT par l'utilisateur nginx ---
if [[ $EUID -eq 0 ]]; then
    chown "$NGINX_UID:$NGINX_UID" edutech.key
    chmod 400 edutech.key
else
    chmod 644 edutech.key
    log_warn "Exécuté sans sudo : clé en 644. Relancer avec sudo pour la restreindre à l'UID $NGINX_UID."
fi
chmod 644 edutech.crt ca.crt

openssl verify -CAfile ca.crt edutech.crt
log_info "Certificats générés dans $CERT_DIR (expiration : $(openssl x509 -in edutech.crt -noout -enddate | cut -d= -f2))"
