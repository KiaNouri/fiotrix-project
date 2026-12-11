#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$(dirname "$SCRIPT_DIR")" && pwd)"
BACKUP_DIR="${BACKUP_DIR:-$PROJECT_DIR/backups}"
LOG_FILE="$BACKUP_DIR/transfer.log"
REMOTE="${REMOTE:-ExamBackup}"   # ssh alias from .ssh/config
REMOTE_DIR="${REMOTE_DIR:-incoming}"

log() { echo "$(date '+%F %T') [$1] ${*:2}" | tee -a "$LOG_FILE"; }
on_error() { log ERROR "failed at line $1 (exit code $2)"; }

trap 'on_error $LINENO $?' ERR

# prevents two transfer at once
exec 9>"$BACKUP_DIR/.transfer.lock"
flock -n 9 || { log ERROR "another transfer is already running"; exit 1; }

# check if backups exist for transfer
shopt -s nullglob
dumps=("$BACKUP_DIR"/pg_backup_*.dump)
[ "${#dumps[@]}" -gt 0 ] || { log ERROR "no backups found in $BACKUP_DIR"; exit 1; }

# set up rsync command in send()
send() {
    rsync -a --partial --timeout=60 --itemize-changes \
        --include="$1" --exclude="*" \
        "$BACKUP_DIR/" "$REMOTE:$REMOTE_DIR/" 2>&1 | tee -a "$LOG_FILE"
}

# start the transfer.
log INFO "transfer started -> $REMOTE:$REMOTE_DIR"
send 'pg_backup_*dump'
send 'pg_backup_*.sha256'

# verify that the files arrived to backup server
ssh "$REMOTE" "cd '$REMOTE_DIR' && sha256sum -c pg_backup_*.sha256" \
    2>&1 | tee -a "$LOG_FILE"

log INFO "transfer finished and verified"
