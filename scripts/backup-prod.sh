#!/usr/bin/env bash
# Production backup for the Docker deployment: Postgres (cyber_studio + n8n) and the studio-data volume (videos, manifests).
# Usage: scripts/backup-prod.sh [backup_dir]    Restore: scripts/restore-prod.sh <db_dump.sql.gz>
# Cron (daily 03:15):  15 3 * * * cd /home/studio/ciphercast && scripts/backup-prod.sh >> backups/cron.log 2>&1
set -euo pipefail
cd "$(dirname "$0")/.."
DEST=${1:-backups}; STAMP=$(date +%Y%m%d_%H%M%S); KEEP=${KEEP:-14}
C="docker compose -f infrastructure/docker-compose.yml -f infrastructure/docker-compose.prod.yml --env-file .env --profile full"
mkdir -p "$DEST"; umask 077
for db in cyber_studio n8n; do
  $C exec -T postgres pg_dump -U studio --clean --if-exists "$db" | gzip > "$DEST/db_${db}_$STAMP.sql.gz"
done
VOL=$(docker volume ls -q | grep -E '(^|_)studio-data$' | head -1)
[ -n "$VOL" ] && docker run --rm -v "$VOL":/data:ro -v "$PWD/$DEST":/out alpine tar czf "/out/studio-data_$STAMP.tgz" -C /data .
for pat in db_cyber_studio_*.sql.gz db_n8n_*.sql.gz studio-data_*.tgz; do
  ls -t "$DEST"/$pat 2>/dev/null | tail -n +$((KEEP+1)) | xargs -r rm -f
done
echo "backup written to $DEST ($STAMP). Copy it off this server (rsync/rclone) - a backup on the same disk is not a backup."
