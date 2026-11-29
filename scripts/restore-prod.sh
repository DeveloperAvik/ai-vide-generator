#!/usr/bin/env bash
# Restores ONE database dump made by backup-prod.sh into the running compose Postgres. Overwrites current data.
# Usage: scripts/restore-prod.sh backups/db_cyber_studio_<stamp>.sql.gz   (database name is taken from the file name)
set -euo pipefail
cd "$(dirname "$0")/.."
F=${1:?usage: restore-prod.sh <db_dump.sql.gz>}
case "$(basename "$F")" in db_cyber_studio_*) DB=cyber_studio;; db_n8n_*) DB=n8n;; *) echo "unrecognised file name" >&2; exit 1;; esac
read -r -p "This OVERWRITES database '$DB' with $F. Type the database name to continue: " ans
[ "$ans" = "$DB" ] || { echo aborted; exit 1; }
C="docker compose -f infrastructure/docker-compose.yml -f infrastructure/docker-compose.prod.yml --env-file .env --profile full"
gunzip -c "$F" | $C exec -T postgres psql -v ON_ERROR_STOP=1 -U studio -d "$DB"
echo "restored $DB"
