#!/bin/sh
# =============================================================================
#  Création du compte applicatif en LECTURE SEULE (principe du moindre privilège)
#  L'API ne peut que lire : même compromise, elle ne peut ni modifier ni
#  supprimer les données.
#  Ce fichier peut être "sourcé" par l'entrypoint (s'il n'est pas exécutable) :
#  il n'utilise donc ni "exit" ni "set -e" (l'entrypoint gère déjà les erreurs).
# =============================================================================

API_PW="$(cat /run/secrets/db_api_password)"

psql -v ON_ERROR_STOP=1 \
     --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" \
     -v api_user="$API_DB_USER" -v api_pw="$API_PW" -v db_name="$POSTGRES_DB" <<'EOSQL'
-- Personne ne peut créer d'objets dans le schéma public par défaut
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
REVOKE ALL ON DATABASE :"db_name" FROM PUBLIC;

CREATE ROLE :"api_user" LOGIN PASSWORD :'api_pw'
    NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT CONNECTION LIMIT 20;

GRANT CONNECT ON DATABASE :"db_name" TO :"api_user";
GRANT USAGE ON SCHEMA public TO :"api_user";
GRANT SELECT ON ALL TABLES IN SCHEMA public TO :"api_user";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO :"api_user";
EOSQL

unset API_PW
