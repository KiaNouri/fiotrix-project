#!/usr/bin/env bash
# This goes to the backup server
# Usage: ./restore.sh [dump-file]
set -Eeuo pipefail
umask 077

SOURCE_DIR="${SOURCE_DIR:-/home/db-backup/incoming}"
IMAGE="${IMAGE:-postgres:16}"
EXPECTED_ROWS="${EXPECTED_ROWS:-1000}"
TABLE="customers"
DB="restore_test"
DBUSER="restore"
LOG_FILE="${LOG_FILE:-$HOME/restore.log}"
CONTAINER="pg_restore_test_$$" # $$ = the proccess ID of current script
WORK_DIR="$(mktemp -d)"

# redirect every stderr to the log
exec 2> >(while IFS= read -r line; do
    echo "$(date '+%F %T') [ERROR] $line" >> "$LOG_FILE"
done)

log() { echo "$(date '+%F %T') [$1] ${*:2}" | tee -a "$LOG_FILE"; }
on_error() { log ERROR "failed at line $1 (exit code $2)"; }
cleanup() {
    docker rm -f "$CONTAINER" > /dev/null 2>&1 || true
    rm -rf "$WORK_DIR"
}

trap 'on_error $LINENO $?' ERR
trap cleanup EXIT

SECONDS=0

# chose the backup file
if [ $# -ge 1 ]; then
    name="$(basename "$1")"
else
    name="$(sudo sh -c "ls -1t '$SOURCE_DIR'/pg_backup_*.dump" | head -n 1 | \
        xargs -n1 basename)"
fi
[ -n "$name" ] || { log ERROR "no backup found in $SOURCE_DIR"; exit 1; }
log INFO "restore test started: $name"

# copy dump and checksum to private temp dir and verify checksum
sudo cp "$SOURCE_DIR/$name" "$SOURCE_DIR/$name.sha256" "$WORK_DIR/"
sudo chown "$(id -u):$(id -g)" "$WORK_DIR"/*
( cd "$WORK_DIR" && sha256sum -c "$name.sha256" )

# start a temporary container with it's data in RAM
docker run -d --name "$CONTAINER" --tmpfs /var/lib/postgresql/data \
    -e POSTGRES_USER="$DBUSER" \
    -e POSTGRES_PASSWORD="$(openssl rand -hex 16)" \
    -e POSTGRES_DB="$DB" \
    "$IMAGE" > /dev/null

# wait for postgresql to become ready
ready=0
for _ in $(seq 1 30); do
    if docker exec "$CONTAINER" pg_isready -h 127.0.0.1 -U "$DBUSER" -d "$DB" -q; then
        ready=1; break
    fi
    sleep 2
done
[ "$ready" -eq 1 ] || { log ERROR "postgres did not become ready in 60s"; exit 1; }

# restore to the temp container
docker exec -i "$CONTAINER" pg_restore -U "$DBUSER" -d "$DB" \
    --no-owner --no-privileges --exit-on-error < "$WORK_DIR/$name"

# verify row count
rows="$(docker exec "$CONTAINER" psql -U "$DBUSER" -d "$DB" -tAc \
    "SELECT count(*) FROM $TABLE")"
if [ "$rows" -eq "$EXPECTED_ROWS" ]; then
    log INFO "SUCCESS: $TABLE has $rows rows (expected $EXPECTED_ROWS) in ${SECONDS}s"
else
    log ERROR "FAIL: $TABLE has $rows rows (expected $EXPECTED_ROWS)"
    exit 1
fi
