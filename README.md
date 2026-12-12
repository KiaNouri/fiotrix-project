# PostgreSQL in Docker: automated backup, off-server transfer and verified restore

A small production-style setup on two Ubuntu 24.04 servers:

- **Server 1 (primary):** PostgreSQL 16 in Docker, Adminer behind nginx with Basic Auth, nightly backup.
- **Server 2 (backup):** receives the backups over SSH, verifies them, and proves they can be restored in a throwaway container.

> A backup that has never been restored is only a hope. This project includes a tested restore and a disaster drill (see RUNBOOK.md).

## Architecture

```
 Server 1 (primary)                          Server 2 (backup)
┌────────────────────────────┐             ┌─────────────────────────────┐
│ nginx :80 (Basic Auth)     │             │ user "db-backup" (no sudo)  │
│   └─> adminer :8080        │   rsync     │ /home/db-backup/incoming/   │
│ postgres:16 + volume       │ ──────────> │ restore.sh                  │
│   (port 5432 NOT published)│  over SSH   │   └─> temp postgres:16      │
│ backup.sh  (cron 02:00)    │ (own key,   │       count rows == 1000    │
│ transfer.sh (cron 02:15)   │  restricted)│                             │
└────────────────────────────┘             └─────────────────────────────┘
```

Server 2 is reached from my PC through Server 1 as a jump host (`ProxyJump`), using its private IP. Server 1 is the only side that initiates connections between the two servers. Server 2 holds no key for Server 1.

## Repository layout

| Path                  | Purpose                                                    |
| --------------------- | ---------------------------------------------------------- |
| `docker-compose.yml`  | postgres:16 (volume + healthcheck), adminer, nginx         |
| `nginx/default.conf`  | Reverse proxy with Basic Auth to Adminer                   |
| `.env.example`        | Template for secrets (copy to `.env`, never commit `.env`) |
| `db/seed.sql`         | Creates `customers` and inserts 1000 rows                  |
| `scripts/backup.sh`   | Dump, checksum, retention (keeps 7), logging               |
| `scripts/transfer.sh` | rsync to Server 2, checksum verified remotely              |
| `scripts/restore.sh`  | Restore test on Server 2 in a temporary container          |
| `RUNBOOK.md`          | Disaster-recovery procedure and drill log                  |
| `evidence/`           | Logs and screenshots proving each task                     |


## Setup summary

### 1. Server hardening (both servers)

- User `deploy` with sudo; root login disabled.
- SSH key-only login. Settings live in `/etc/ssh/sshd_config.d/00-hardening.conf`: `PermitRootLogin no`, `PasswordAuthentication no`, `KbdInteractiveAuthentication no`, `PubkeyAuthentication yes`, `MaxAuthTries 3`. The file name starts with `00-` so it is read first (for most options the first value wins).
- Validated with `sshd -t` and the effective config checked with `sshd -T` before reloading.
- `ufw`: default deny incoming, allow only the SSH port (and port 80 on Server 1). On Server 2, SSH is allowed only from Server 1's private IP.

### 2. Docker (both servers)

 **Docker was installed from Docker's official .deb files**.

Images are copied from my PC to the servers:

```bash
# on laptop
docker pull postgres:16 && docker pull nginx:stable-alpine && docker pull adminer
docker save postgres:16 nginx:stable-alpine adminer | gzip > images.tar.gz
scp images.tar.gz server:~/

# load on the server
gunzip -c images.tar.gz | docker load
docker images
```

### 3. Compose stack (Server 1)

- `postgres:16` with named volume `pgdata` and a `pg_isready` healthcheck.
- `adminer` reachable only through nginx.
- `nginx` is the only service with a published port (`80`) and requires Basic Auth.
- Port 5432 is **not** published (Docker bypasses ufw for published ports, so the safest rule is not to publish it).
- Secrets come from `.env` (`chmod 600`, git-ignored).

```bash
htpasswd -c nginx/.htpasswd admin          # package: apache2-utils
docker compose up -d
docker compose ps                          # postgres should become "healthy"
```

### 4. Sample data

```bash
docker compose exec -T postgres sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB"' < db/seed.sql
docker compose exec postgres sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "SELECT count(*) FROM customers"'   # 1000
```

## Backup (`backup.sh`)

- Runs `pg_dump -Fc` (custom format, compressed) **inside** the Postgres container, so client and server versions always match and no password is needed (local socket).
- Writes to a `.part` temp file, checks it is non-empty and readable by `pg_restore -l`, then renames it atomically to `pg_backup_YYYYmmdd_HHMMSS.dump`.
- Creates and verifies a `.sha256` checksum.
- Keeps the newest **7** backups, deleting older dumps and their checksums.
- `flock` prevents two runs at the same time; `set -Eeuo pipefail` and `trap` handle errors; everything is logged to `backups/backup.log`.

## Scheduling

Cron (user `deploy`), server timezone **Asia/Tehran**:

```
0 2 * * *  /bin/bash /home/deploy/fiotrix-project/scripts/backup.sh
15 2 * * * /bin/bash /home/deploy/fiotrix-project/scripts/transfer.sh
```

Cron runs with a minimal environment, so `PATH` is set in the crontab, the scripts use absolute paths and `docker compose exec -T` (no TTY).

## Transfer (`transfer.sh`)

- A **separate** passphrase-less key (`~/.ssh/backup_ed25519`) is used only for this job.
- On Server 2 it logs in as the unprivileged user `backup`, with `from="<Server 1 private IP>",restrict` in `authorized_keys` (usable only from Server 1; no PTY, no forwarding).
- `StrictHostKeyChecking yes` and `BatchMode yes` make unattended runs fail fast instead of trusting unknown hosts or hanging on a prompt.
- `rsync -a --partial` sends dumps first and checksums second. **`--delete` is deliberately not used**, so deleting backups on Server 1 can never delete the copies on Server 2.
- After the transfer, `sha256sum -c` runs on Server 2 against the files that actually arrived.

SSH config on Server 1 (shape only, values are placeholders):

```
Host ExamBackup
    HostName <SERVER2_PRIVATE_IP>
    Port <SSH_PORT>
    User db-backup
    IdentityFile ~/.ssh/backup_ed25519
    IdentitiesOnly yes
    BatchMode yes
    ConnectTimeout 10
    StrictHostKeyChecking yes
```

## Restore test (`restore.sh`, Server 2)

bash

```bash
./restore.sh                 # newest backup
./restore.sh <dump-file>     # a specific backup
```

1. Picks the newest dump and verifies its checksum **before** doing anything else.
2. Starts a throwaway `postgres:16` container (no published ports, data in RAM via `--tmpfs`).
3. Waits for the real server with `pg_isready -h 127.0.0.1` (the TCP check skips the temporary init-phase server).
4. Streams the dump into `pg_restore --no-owner --no-privileges --exit-on-error`.
5. Counts the rows in `customers`; the test passes only if the result is **1000**.
6. A `trap` removes the container and temp files on success, failure and Ctrl+C.

## Disaster recovery

The drill (destroy Server 1's database volume, pull the backup back from Server 2, restore, verify) is documented step by step in RUNBOOK.md..

## Security summary

- SSH: key-only, root login disabled, `MaxAuthTries 3`, firewall allows only what is needed.
- Backup key: separate, restricted (`from=`, `restrict`), unprivileged user, host key verified.
- Database is never exposed (5432 not published); Adminer only via nginx with Basic Auth.
- No secrets in Git: `.env`, `nginx/.htpasswd`, keys and `backups/` are in `.gitignore`. History was scanned before delivery.
- Known trade-off: members of the `docker` group are effectively root on the host.

## Evidence

All proofs are in `evidence/`:

| Directory | Shows                                                                           |
| --------- | ------------------------------------------------------------------------------- |
| `task1`   | SSH and ufw settings on both servers                                            |
| `task2-3` | `docker compose ps`, 401/200 curl tests, closed 5432, Adminer login screenshots |
| `task4-5` | 1000 rows, backup run, retention, a failed run                                  |
| `day6-7`  | Transfer with checksum `OK`, crontab, cron log                                  |
| `task8`   | Restore test success (1000 rows), no leftover containers                        |

