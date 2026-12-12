# RUNBOOK: PostgreSQL data recovery drill

## 0. Setup a mark timestamp

```bash
mark() { echo "$(date '+%F %T')  $*" | tee -a ~/drill-timeline.txt; }
mark "drill started"
```

## 1. Record row count and fingerprint (md5)

```bash
cd ~/fiotrix-project
docker compose exec -T postgres sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "SELECT count(*), md5(string_agg(id||name||email, '"','"' ORDER BY id)) FROM customers"' | tee ~/baseline.txt
```

## 2. Ensure backup exists on server 2 and works
```bash
# on ExamTest1
ssh ExamBackup 'ls -1t incoming/pg_backup_*.dump'

# on ExamTest2
./fiotrix-project/restore.sh
```
ExamTest2 output:
2026-12-12 14:17:46 [INFO] restore test started: pg_backup_20261212_124916.dump
pg_backup_20261212_124916.dump: OK
2026-12-12 14:17:49 [INFO] SUCCESS: customers has 1000 rows (expected 1000) in 10s

## 3. Destroy database in ExamTest1

```bash
mark "DISASTER: destroying database volume"
docker compose down -v
docker volume ls | grep pgdata || echo "volume gone"
docker compose ps   # no container should be running
```

## 4. pull backup from ExamBackup

```bash
mark "RECOVERY: pulling backup from server 2"
umask 077; mkdir -p ~/restore_in
NAME=$(ssh ExamBackup 'ls -1t incoming/pg_backup_*.dump | head -n1 | xargs -n1 basename')
echo "$NAME"  # output: pg_backup_20261212_124916.dump
rsync -a --partial --timeout=60 "ExamBackup:incoming/$NAME" "ExamBackup:incoming/$NAME.sha256" ~/restore_in/
cd ~/restore_in && sha256sum -c "$NAME.sha256" && cd ~/fiotrix-project  # output: pg_backup_20261212_124916.dump: OK
```

## 5. Recreate PostgreSQL container

```bash
mark "RECOVERY: starting empty postgres container"
docker compose up -d postgres
docker compose ps       # postgres must be up and healthy
```

## 6. Restore the data

```bash
mark "RECOVERY: pg_restore"
docker compose exec -T postgres sh -c 'pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --no-owner --no-privileges --exit-on-error' < ~/restore_in/"$NAME"
```

## 7. Recreate other containers

```bash
mark "RECOVERY: starting adminer + nginx containers"
docker compose up -d
docker compose ps  # all 3 containers should be up
```

## 8. Varification

```bash
mark "VARIFY: starting varification"
# output of next 2 lines must be the same
docker compose exec -T postgres sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "SELECT count(*), md5(string_agg(id||name||email, '"','"' ORDER BY id)) FROM customers"'
cat ~/baseline.txt

# check if web path works
curl -s -o /dev/null -w '%{http_code}\n' http://localhost/  # 401
curl -s -o /dev/null -w '%{http_code}\n' -u admin:<password> http://localhost/  # 200

 mark "DRILL COMPLETE: service verified"
```

## Drill Log (drill-timeline.txt)

2026-12-12 14:23:00 drill started
2026-12-12 14:26:59 DISASTER: destroying database volume
2026-12-12 14:28:54 RECOVERY: pulling backup from server 2
2026-12-12 14:35:01 RECOVERY: starting empty postgres container
2026-12-12 14:37:31 RECOVERY: pg_restore
2026-12-12 14:42:26 RECOVERY: starting adminer + nginx containers
2026-12-12 14:44:47 VARIFY: starting varification
2026-12-12 14:51:33 DRILL COMPLETE: service verified
