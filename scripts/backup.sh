#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$(dirname "$SCRIPT_DIR")" && pwd)"
COMPOSE_FILE="${COMPOSE_FILE:-$PROJECT_DIR/docker-compose.yml}"
BACKUP_DIR="${BACKUP_DIR:-$PROJECT_DIR/backups}"
LOG_FILE="$BACKUP_DIR/backup.log"
KEEP=7

mkdir -p "$BACKUP_DIR"

# redirect every stderr to the log
exec 2> >(while IFS= read -r line; do
    echo "$(date '+%F %T') [ERROR] $line" >> "$LOG_FILE"
done)

FILE="pg_backup_$(date +%Y%m%d_%H%M%S).dump"
TMP="$BACKUP_DIR/.$FILE.part"

# loging and error handling
log() { echo "$(date '+%F %T') [$1] ${*:2}" | tee -a "$LOG_FILE"; }
on_error() { log ERROR "failed at line $1 (exit code $2)"; }
cleanup() { rm -f "$TMP"; }

trap 'on_error $LINENO $?' ERR
trap cleanup EXIT

# prevent two backups running at once
exec 9>"$BACKUP_DIR/.lock"
flock -n 9 || { log ERROR "another backup is already in running"; exit 1; }

# start the backup and dump it to a temp file
log INFO "backup started: $FILE"
docker compose -f "$COMPOSE_FILE" exec -T postgres \
    sh -c 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc' > "$TMP"

# checks for non-empty and readable by pg_restore
[ -s "$TMP" ] || { log ERROR "dump is empty"; exit 1; }
docker compose -f "$COMPOSE_FILE" exec -T postgres \
    pg_restore -l < "$TMP" > /dev/null

# publish backup then checksum
mv "$TMP" "$BACKUP_DIR/$FILE"
(
    cd "$BACKUP_DIR" &&
    sha256sum "$FILE" > "$FILE.sha256" &&
    sha256sum -c "$FILE.sha256"
)
log INFO "backup ok: $FILE ($(du -h "$BACKUP_DIR/$FILE" | cut -f1))"

# keep only $KEEP backups. remove the rest with their checksums.
mapfile -t old < <(ls -1t "$BACKUP_DIR"/pg_backup_*.dump | \
    tail -n +$((KEEP + 1)))
for f in "${old[@]}"; do
    rm -f -- "$f" "$f.sha256"
    log INFO "deleted old backup: $(basename "$f")"
done

log INFO "backup finished"
