#!/usr/bin/env bash
set -Eeuo pipefail

engine=${CONTAINER_ENGINE:-docker}
image=${BACKUP_IMAGE:?Set BACKUP_IMAGE to the image under test}
major=${TEST_PG_MAJOR:-19}
case "$major" in 15|16|17|18|19) ;; *) echo "TEST_PG_MAJOR must be 15, 16, 17, 18 or 19" >&2; exit 2;; esac
command -v "$engine" >/dev/null
here=$(cd "$(dirname "$0")" && pwd)
prefix="pgbackup-smoke-${major}-$$-${RANDOM}"
network="$prefix-net"
volume="$prefix-data"
hooksvol="$prefix-hooks"
source="$prefix-source"
target="$prefix-target"
web="$prefix-web"
containers=()
cleanup() {
  local c
  for c in "${containers[@]}"; do "$engine" rm -fv "$c" >/dev/null 2>&1 || :; done
  "$engine" network rm "$network" >/dev/null 2>&1 || :
  "$engine" volume rm -f "$volume" >/dev/null 2>&1 || :
  "$engine" volume rm -f "$hooksvol" >/dev/null 2>&1 || :
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
note() { echo "==> $*"; }
wait_for() {
  local seconds=$1; shift
  local end=$((SECONDS + seconds))
  local start=$SECONDS
  local last_beat=$start
  until "$@"; do
    (( SECONDS < end )) || fail "Timed out waiting for: $*"
    # Heartbeat so long boundary waits do not look like a hang in CI logs.
    if (( SECONDS - last_beat >= 20 )); then
      last_beat=$SECONDS
      echo "  still waiting for: $* ($((SECONDS - start))s elapsed)"
    fi
    sleep 2
  done
}
runclient() { "$engine" run --rm --network "$network" -v "$volume:/work" "$@"; }
# The volume is initialized inside the engine's user namespace, not with host chown.
"$engine" network create "$network" >/dev/null
"$engine" volume create "$volume" >/dev/null
"$engine" volume create "$hooksvol" >/dev/null
runclient --user 0 "$image" bash -c 'mkdir -p /work/{plain,custom,directory,cluster,schedule,arbitrary,secrets,hooks,control}; chmod 777 /work /work/{plain,custom,directory,cluster,schedule,arbitrary,control}; cp -a /hooks/. /work/hooks/; chmod 755 /work/hooks; chown 999:999 /work/secrets; chmod 700 /work/secrets'
for spec in "$source:source:source_admin" "$target:target:target_admin"; do
  IFS=: read -r name alias admin <<<"$spec"
  containers+=("$name")
  "$engine" run -d --name "$name" --network "$network" --network-alias "$alias" \
    -e POSTGRES_USER="$admin" -e POSTGRES_PASSWORD=server-secret \
    "docker.io/library/postgres:${major}-alpine" >/dev/null
done
# The entrypoint's temporary server accepts Unix sockets before initialization
# finishes. Only the final server listens on TCP; do not race its restart.
ready_db() { "$engine" exec "$1" pg_isready -h 127.0.0.1 -U "$2" >/dev/null 2>&1; }
wait_for 120 ready_db "$source" source_admin
wait_for 120 ready_db "$target" target_admin
sqlsource() { "$engine" exec -e PGPASSWORD=server-secret "$source" psql -X -v ON_ERROR_STOP=1 -U source_admin -d "${1:-postgres}" -Atc "$2"; }
sqltarget() { "$engine" exec -e PGPASSWORD=server-secret "$target" psql -X -v ON_ERROR_STOP=1 -U target_admin -d "${1:-postgres}" -Atc "$2"; }
for spec in "$source:source_admin" "$target:target_admin"; do
  IFS=: read -r name admin <<<"$spec"
  version=$("$engine" exec "$name" psql -X -U "$admin" -d postgres -Atc 'SHOW server_version_num')
  (( version / 10000 == major )) || fail "server major mismatch: $version"
done
for db in alpha beta; do
  sqlsource postgres "CREATE DATABASE $db" >/dev/null
  sqlsource "$db" "CREATE TABLE public.backup_probe(id integer primary key, payload text); INSERT INTO public.backup_probe VALUES (1, 'client-only-ok')" >/dev/null
done
sqlsource postgres 'CREATE ROLE smoke_source_role LOGIN' >/dev/null
sqltarget postgres 'CREATE ROLE source_admin NOLOGIN' >/dev/null
note 'Checking image identity and clients'
runclient "$image" bash -ec '
  test "$(id -u):$(id -g)" = 999:999
  for p in postgres initdb go go-cron; do ! command -v "$p"; done
  test "$(awk "/^CapEff:/ {print \$2}" /proc/self/status)" = 0000000000000000
  for p in pg_dump pg_restore; do "$p" --version; done
' | while read -r line; do [[ $line =~ ^pg_(dump|restore)\ \(PostgreSQL\)\ ${major}([.]|$) ]] || fail "unexpected client version: $line"; done
base=(-e POSTGRES_HOST=source -e POSTGRES_USER=source_admin -e POSTGRES_PASSWORD=server-secret -e POSTGRES_DB=alpha,beta)
backup() { local dir=$1; shift; runclient "${base[@]}" -e BACKUP_DIR="/work/$dir" "$@" "$image" /backup.sh; }
client_sql() { local db=$1; shift; runclient -e PGPASSWORD=server-secret "$image" psql -X -v ON_ERROR_STOP=1 -h target -U target_admin -d "$db" "$@"; }
reset_target() { for db in alpha beta; do sqltarget postgres "DROP DATABASE IF EXISTS $db" >/dev/null; sqltarget postgres "CREATE DATABASE $db" >/dev/null; done; }
assert_data() { local db; for db in alpha beta; do [[ $(sqltarget "$db" 'SELECT payload FROM public.backup_probe WHERE id=1') == client-only-ok ]] || fail "restored data mismatch ($db)"; done; }
restore_format() {
  local dir=$1 format=$2 db path
  reset_target
  for db in alpha beta; do
    path=$(runclient "$image" bash -ec 'find "$1/last" -maxdepth 1 -name "$2-*" ! -name "*-latest*" -print -quit' _ "/work/$dir" "$db")
    [[ -n $path ]] || fail "missing $format backup for $db"
    if [[ $format == plain ]]; then
      runclient -e PGPASSWORD=server-secret "$image" bash -o pipefail -c 'gzip -dc "$1" | psql -X -v ON_ERROR_STOP=1 -h target -U target_admin -d "$2"' _ "$path" "$db"
    else
      runclient -e PGPASSWORD=server-secret "$image" pg_restore --exit-on-error -h target -U target_admin -d "$db" "$path"
    fi
  done
  assert_data
}
note 'Waiting for an offline source before producing a restorable backup'
"$engine" stop -t 30 "$source" >/dev/null
delayed="$prefix-delayed"; containers+=("$delayed")
"$engine" run -d --name "$delayed" --network "$network" -v "$volume:/work" \
  "${base[@]}" -e BACKUP_DIR=/work/plain -e BACKUP_WAIT_TIMEOUT=120 "$image" /backup.sh >/dev/null
waiting_for_source() {
  "$engine" logs "$delayed" 2>&1 | grep -F 'Waiting for PostgreSQL to accept connections' >/dev/null
}
wait_for 30 waiting_for_source
runclient "$image" test ! -e /work/plain/last
"$engine" start "$source" >/dev/null
[[ $("$engine" wait "$delayed") == 0 ]] || { "$engine" logs "$delayed"; fail 'backup did not recover when PostgreSQL started'; }

note 'Checking readiness timeout leaves existing backups intact'
runclient "${base[@]}" -e POSTGRES_HOST=127.0.0.1 -e POSTGRES_PORT=1 \
  -e BACKUP_DIR=/work/plain -e BACKUP_WAIT_TIMEOUT=2 -e BACKUP_KEEP_DAYS=0 "$image" bash -o pipefail -ec '
    touch -d "2 days ago" /work/plain/daily/alpha-expired.sql.gz
    inventory() { find /work/plain -mindepth 2 -printf "%p %y %i %s %T@ %l\n" | sort; }
    before=$(inventory)
    if /backup.sh; then echo "Backup accepted an offline PostgreSQL endpoint" >&2; exit 1; fi
    test "$(cat /tmp/pgbackup-state/last-exit)" -gt 0
    if /healthcheck.sh; then echo "Healthcheck accepted readiness failure" >&2; exit 1; fi
    test "$(inventory)" = "$before"
  '
note 'Restoring both databases in all formats'
restore_format plain plain
backup custom -e POSTGRES_EXTRA_OPTS=-Fc -e BACKUP_SUFFIX=.dump
restore_format custom custom
backup directory -e POSTGRES_EXTRA_OPTS=-Fd -e BACKUP_SUFFIX=.dir
restore_format directory directory
note 'Restoring cluster into a server with a different administrator'
backup cluster -e POSTGRES_DB=postgres -e POSTGRES_CLUSTER=TRUE -e POSTGRES_EXTRA_OPTS=
for db in alpha beta; do sqltarget postgres "DROP DATABASE $db" >/dev/null; done
sqltarget postgres 'DROP ROLE source_admin' >/dev/null
runclient -e PGPASSWORD=server-secret "$image" bash -o pipefail -c 'gzip -dc /work/cluster/last/postgres-latest.sql.gz | psql -X -v ON_ERROR_STOP=1 -h target -U target_admin -d postgres'
assert_data
[[ $(sqltarget postgres "SELECT count(*) FROM pg_roles WHERE rolname='smoke_source_role'") == 1 ]] || fail 'cluster role missing'
note 'Testing arbitrary numeric UID and secrets'
runclient --user 0 "$image" bash -ec 'chown 12345:12345 /work/arbitrary'
runclient --user 12345:12345 "${base[@]}" -e BACKUP_DIR=/work/arbitrary "$image" /backup.sh
runclient --user 0 "$image" bash -ec 'mkdir /work/arbitrary-start; chown 12345:12345 /work/arbitrary-start'
arbitrary="$prefix-arbitrary"; containers+=("$arbitrary")
"$engine" run -d --name "$arbitrary" --network "$network" -v "$volume:/work" --user 12345:12345 "${base[@]}" -e POSTGRES_DB=alpha -e BACKUP_DIR=/work/arbitrary-start -e BACKUP_ON_START=TRUE -e SCHEDULE=@yearly "$image" >/dev/null
arbitrary_ready() { "$engine" exec "$arbitrary" /healthcheck.sh >/dev/null 2>&1 && "$engine" exec "$arbitrary" test -f /work/arbitrary-start/last/alpha-latest.sql.gz >/dev/null 2>&1; }
wait_for 60 arbitrary_ready
"$engine" exec "$arbitrary" bash -ec 'test "$(id -u):$(id -g)" = 12345:12345; test -w /tmp/pgbackup-state'
"$engine" stop -t 30 "$arbitrary" >/dev/null
runclient --user 999:999 "$image" bash -ec 'printf "alpha beta\n" > /work/secrets/db; printf "source\n" > /work/secrets/host; printf "5432\n" > /work/secrets/port; printf "source_admin\n" > /work/secrets/user; printf "server-secret\n" > /work/secrets/password; printf "source:5432:*:source_admin:server-secret\n" > /work/secrets/passfile; chmod 600 /work/secrets/*'
secretbase=(-e POSTGRES_HOST=ignored.invalid -e POSTGRES_PORT=1 -e POSTGRES_HOST_FILE=/work/secrets/host -e POSTGRES_PORT_FILE=/work/secrets/port -e POSTGRES_DB_FILE=/work/secrets/db -e POSTGRES_USER_FILE=/work/secrets/user -e BACKUP_DIR=/work/plain)
runclient "${secretbase[@]}" -e POSTGRES_PASSWORD_FILE=/work/secrets/password "$image" /backup.sh
runclient "${secretbase[@]}" -e POSTGRES_PASSFILE_STORE=/work/secrets/passfile "$image" /backup.sh
if runclient --user 12345:12345 "${secretbase[@]}" -e POSTGRES_PASSWORD_FILE=/work/secrets/password "$image" /backup.sh; then fail 'unreadable secrets were accepted'; fi
if runclient "${base[@]}" -e BACKUP_DIR=/work/plain "$image" bash -c 'touch /tmp/pgbackup-state; exec /backup.sh'; then fail 'state path conflict was accepted'; fi
note 'Checking invalid schedules and supported descriptors'
for schedule in '@every 1s' '* * * * * *' $'* * * * *\n* * * * * touch /work/injected' 'not-a-cron'; do
  if runclient "${base[@]}" -e BACKUP_DIR=/work/schedule -e BACKUP_ON_START=TRUE -e SCHEDULE="$schedule" "$image" /init.sh; then fail "accepted invalid schedule $schedule"; fi
  runclient "$image" bash -ec 'test ! -e /work/injected && test -z "$(find /work/schedule -mindepth 1 -print -quit)"'
done
# Valid descriptors must survive startup validation without waiting for a calendar event.
for schedule in @yearly @annually @monthly @weekly @daily @hourly @midnight; do
  name="$prefix-descriptor-${schedule#@}"; containers+=("$name")
  "$engine" run -d --name "$name" --network "$network" -v "$volume:/work" "${base[@]}" -e BACKUP_DIR=/work/schedule -e BACKUP_ON_START=FALSE -e SCHEDULE="$schedule" "$image" >/dev/null
  sleep 2
  [[ $("$engine" inspect -f '{{.State.Running}}' "$name") == true ]] || fail "descriptor rejected: $schedule"
  "$engine" stop -t 10 "$name" >/dev/null
done
note 'Checking startup backup before any scheduled calendar event'
runclient --user 0 "$image" bash -ec 'mkdir /work/startup; chmod 777 /work/startup'
startup="$prefix-startup"; containers+=("$startup")
"$engine" run -d --name "$startup" --network "$network" -v "$volume:/work" "${base[@]}" -e POSTGRES_DB=alpha -e BACKUP_DIR=/work/startup -e BACKUP_ON_START=TRUE -e SCHEDULE=@yearly "$image" >/dev/null
startup_done() { runclient "$image" test -f /work/startup/last/alpha-latest.sql.gz >/dev/null 2>&1; }
wait_for 60 startup_done
"$engine" stop -t 30 "$startup" >/dev/null
sqltarget postgres 'DROP DATABASE alpha' >/dev/null
sqltarget postgres 'CREATE DATABASE alpha' >/dev/null
runclient -e PGPASSWORD=server-secret "$image" bash -o pipefail -c 'gzip -dc /work/startup/last/alpha-latest.sql.gz | psql -X -v ON_ERROR_STOP=1 -h target -U target_admin -d alpha'
[[ $(sqltarget alpha 'SELECT payload FROM backup_probe WHERE id=1') == client-only-ok ]] || fail 'startup dump did not restore'
note 'Starting webhook fixture and testing retention, hooks and health recovery'
containers+=("$web")
"$engine" create --name "$web" --network "$network" --network-alias webhook docker.io/library/python:3-alpine python /fixture.py >/dev/null
"$engine" cp "$here/webhook-server.py" "$web:/fixture.py"
"$engine" start "$web" >/dev/null
web_ready() { runclient "$image" curl -fsS http://webhook:8080/ >/dev/null 2>&1; }
wait_for 60 web_ready
runclient --user 0 -v "$hooksvol:/test-hooks" "$image" bash -ec '
  cp -a /work/hooks/. /test-hooks/
  for n in 10-first 20-second; do
    printf "#!/bin/sh\nprintf '\''%%s %%s\\\\n'\'' \"\$1\" \"\$0\" >> /work/control/hook-events\n" > "/test-hooks/$n"
    chmod 755 "/test-hooks/$n"
  done
'
backup plain -v "$hooksvol:/hooks" -e POSTGRES_DB=alpha
if backup plain -v "$hooksvol:/hooks" -e POSTGRES_DB=alpha -e POSTGRES_PASSWORD=incorrect; then fail 'backup accepted wrong password'; fi
runclient "$image" bash -ec '
  expected=$(printf "pre-backup /hooks/10-first\npre-backup /hooks/20-second\npost-backup /hooks/20-second\npost-backup /hooks/10-first\npre-backup /hooks/10-first\npre-backup /hooks/20-second\nerror /hooks/10-first\nerror /hooks/20-second")
  test "$(cat /work/control/hook-events)" = "$expected"
'
runclient --user 0 -v "$hooksvol:/test-hooks" "$image" rm /test-hooks/10-first /test-hooks/20-second
webargs=(-e WEBHOOK_URL=http://webhook:8080/general -e WEBHOOK_PRE_BACKUP_URL=http://webhook:8080/pre -e WEBHOOK_POST_BACKUP_URL=http://webhook:8080/post -e WEBHOOK_ERROR_URL=http://webhook:8080/error)
runclient "$image" bash -ec 'for d in last daily weekly monthly; do mkdir -p "/work/schedule/$d"; echo sentinel > "/work/schedule/$d/alpha-expired.sql.gz"; touch -d "400 days ago" "/work/schedule/$d/alpha-expired.sql.gz"; done'
backup schedule -e POSTGRES_DB=alpha -e BACKUP_KEEP_MINS=1 -e BACKUP_KEEP_DAYS=1 -e BACKUP_KEEP_WEEKS=1 -e BACKUP_KEEP_MONTHS=1 "${webargs[@]}"
runclient "$image" bash -ec '
  for d in last daily weekly monthly; do test ! -e "/work/schedule/$d/alpha-expired.sql.gz"; done
  f=$(readlink /work/schedule/last/alpha-latest.sql.gz); test -n "$f"; test -f "/work/schedule/last/$f"
  inode=$(stat -c %i "/work/schedule/last/$f")
  for d in daily weekly monthly; do f=$(readlink "/work/schedule/$d/alpha-latest.sql.gz"); test "$(stat -c %i "/work/schedule/$d/$f")" = "$inode"; done
  for d in last daily weekly monthly; do echo sentinel > "/work/schedule/$d/alpha-expired.sql.gz"; touch -d "400 days ago" "/work/schedule/$d/alpha-expired.sql.gz"; done
  readlink /work/schedule/last/alpha-latest.sql.gz > /work/control/before
  stat -Lc %i /work/schedule/daily/alpha-latest.sql.gz > /work/control/daily-before
'
# Changing the server password makes the scheduled job fail without replacing its configuration.
sqlsource postgres "ALTER ROLE source_admin PASSWORD 'temporarily-changed'" >/dev/null
sched="$prefix-schedule"; containers+=("$sched")
"$engine" run -d --name "$sched" --network "$network" -v "$volume:/work" "${base[@]}" -e POSTGRES_DB=alpha -e BACKUP_DIR=/work/schedule -e BACKUP_ON_START=FALSE -e VALIDATE_ON_START=FALSE -e SCHEDULE='* * * * *' -e BACKUP_KEEP_MINS=1 -e BACKUP_KEEP_DAYS=1 -e BACKUP_KEEP_WEEKS=1 -e BACKUP_KEEP_MONTHS=1 "${webargs[@]}" "$image" >/dev/null
unhealthy() { "$engine" exec "$sched" bash -c 'test -f /tmp/pgbackup-state/last-exit && ! /healthcheck.sh' >/dev/null 2>&1; }
wait_for 100 unhealthy
runclient "$image" bash -ec 'for d in last daily weekly monthly; do test -f "/work/schedule/$d/alpha-expired.sql.gz"; done; test "$(readlink /work/schedule/last/alpha-latest.sql.gz)" = "$(cat /work/control/before)"; test "$(stat -Lc %i /work/schedule/daily/alpha-latest.sql.gz)" = "$(cat /work/control/daily-before)"'
# Use local trust/socket authentication to restore the source password.
"$engine" exec "$source" psql -X -v ON_ERROR_STOP=1 -U source_admin -d postgres -c "ALTER ROLE source_admin PASSWORD 'server-secret'" >/dev/null
healthy() { "$engine" exec "$sched" /healthcheck.sh >/dev/null 2>&1; }
wait_for 100 healthy
runclient "$image" bash -ec 'for d in last daily weekly monthly; do test ! -e "/work/schedule/$d/alpha-expired.sql.gz"; done; test "$(readlink /work/schedule/last/alpha-latest.sql.gz)" != "$(cat /work/control/before)"'
sqltarget postgres 'DROP DATABASE alpha' >/dev/null
sqltarget postgres 'CREATE DATABASE alpha' >/dev/null
runclient -e PGPASSWORD=server-secret "$image" bash -o pipefail -c 'gzip -dc /work/schedule/last/alpha-latest.sql.gz | psql -X -v ON_ERROR_STOP=1 -h target -U target_admin -d alpha'
[[ $(sqltarget alpha 'SELECT payload FROM backup_probe WHERE id=1') == client-only-ok ]] || fail 'scheduled dump did not restore'
"$engine" stop -t 30 "$sched" >/dev/null
"$engine" logs "$sched" 2>&1 | { ! grep -F 'server-secret'; } || fail 'password leaked in logs'
"$engine" exec "$web" python -c 'import json,urllib.request; x=json.load(urllib.request.urlopen("http://localhost:8080/")); expected=[("/pre","pre-backup"),("/general","post-backup"),("/post","post-backup"),("/pre","pre-backup"),("/general","error"),("/error","error"),("/pre","pre-backup"),("/general","post-backup"),("/post","post-backup")]; actual=[(r["path"],r["body"].get("status")) for r in x]; assert actual == expected, actual; assert "server-secret" not in json.dumps(x)'
# Status must be exactly zero and never contain credentials; malformed and missing are failures.
health="$prefix-health"; containers+=("$health")
"$engine" run -d --name "$health" --network "$network" -v "$volume:/work" "${base[@]}" -e BACKUP_DIR=/work/plain -e BACKUP_ON_START=FALSE -e SCHEDULE=@daily "$image" >/dev/null
health_ready() { "$engine" exec "$health" test -f /tmp/pgbackup-state/last-exit >/dev/null 2>&1; }
wait_for 30 health_ready
"$engine" exec "$health" bash -ec 'test "$(cat /tmp/pgbackup-state/last-exit)" = 0; ! grep -F server-secret /tmp/pgbackup-state/last-exit; printf "0x\n" > /tmp/pgbackup-state/last-exit; ! /healthcheck.sh; printf "0\n" > /tmp/pgbackup-state/last-exit; chmod 000 /tmp/pgbackup-state/last-exit; ! /healthcheck.sh; chmod 600 /tmp/pgbackup-state/last-exit; rm /tmp/pgbackup-state/last-exit; ! /healthcheck.sh'
"$engine" stop -t 10 "$health" >/dev/null
note 'Testing startup non-overlap and graceful shutdown'
# Inject a hook into a private copy of the image hooks. It records overlap and blocks
# until just past the next minute boundary (min 20s so the harness can SIGTERM it
# while blocked, even under QEMU); no scheduler-specific test mode is used.
runclient --user 0 "$image" bash -c 'cat > /work/hooks/10-slow <<'"'"'HOOK'"'"'
#!/bin/sh
[ "$1" = pre-backup ] || exit 0
if ! mkdir /work/control/active 2>/dev/null; then touch /work/control/overlap; exit 1; fi
trap '"'"'rmdir /work/control/active'"'"' EXIT
printf "start\n" >> /work/control/jobs
until_boundary=$((64 - $(date +%s) % 60))
if [ "$until_boundary" -lt 20 ]; then until_boundary=20; fi
sleep "$until_boundary"
printf "finished\n" >> /work/control/jobs
HOOK
chmod 755 /work/hooks/10-slow'
runclient --user 0 -v "$hooksvol:/test-hooks" "$image" bash -ec 'cp -a /work/hooks/. /test-hooks/'
runclient --user 0 "$image" bash -ec 'mkdir /work/signal-start /work/signal-drain; chmod 777 /work/signal-start /work/signal-drain'
restore_signal() {
  local dir=$1
  sqltarget postgres 'DROP DATABASE alpha' >/dev/null
  sqltarget postgres 'CREATE DATABASE alpha' >/dev/null
  runclient -e PGPASSWORD=server-secret "$image" bash -o pipefail -c 'gzip -dc "/work/$1/last/alpha-latest.sql.gz" | psql -X -v ON_ERROR_STOP=1 -h target -U target_admin -d alpha' _ "$dir"
  [[ $(sqltarget alpha 'SELECT payload FROM backup_probe WHERE id=1') == client-only-ok ]] || fail "$dir backup did not restore"
}
file_exists() { runclient "$image" test -e "$1" >/dev/null 2>&1; }
start="$prefix-start"; containers+=("$start")
"$engine" run -d --name "$start" --network "$network" -v "$volume:/work" -v "$hooksvol:/hooks" "${base[@]}" -e POSTGRES_DB=alpha -e BACKUP_DIR=/work/signal-start -e BACKUP_ON_START=TRUE -e SCHEDULE='* * * * *' "$image" >/dev/null
wait_for 30 file_exists /work/control/active
"$engine" stop -t 110 "$start" >/dev/null
runclient "$image" bash -ec 'test ! -e /work/control/active; test ! -e /work/control/overlap; test "$(cat /work/control/jobs)" = "$(printf "start\nfinished")"; test -f /work/signal-start/last/alpha-latest.sql.gz; rm /work/control/jobs'
startup_logs=$("$engine" logs "$start" 2>&1)
if grep -E 'read crontab: /tmp/pgbackup-state/crontab("|$)' <<< "$startup_logs"; then
  fail 'scheduler started after initial SIGTERM'
fi
restore_signal signal-start
# Startup completes before the scheduler starts, even across a cron boundary.
drain="$prefix-drain"; containers+=("$drain")
"$engine" run -d --name "$drain" --network "$network" -v "$volume:/work" -v "$hooksvol:/hooks" "${base[@]}" -e POSTGRES_DB=alpha -e BACKUP_DIR=/work/signal-drain -e BACKUP_ON_START=TRUE -e SCHEDULE='* * * * *' "$image" >/dev/null
two_jobs() { runclient "$image" bash -c 'test -f /work/control/jobs && test "$(grep -c "^start$" /work/control/jobs)" -ge 2' >/dev/null 2>&1; }
wait_for 170 two_jobs
runclient "$image" test ! -e /work/control/overlap
"$engine" stop -t 110 "$drain" >/dev/null
runclient "$image" bash -ec 'test ! -e /work/control/active; test ! -e /work/control/overlap; test "$(grep -c "^start$" /work/control/jobs)" = 2; test "$(grep -c "^finished$" /work/control/jobs)" = 2; test -f /work/signal-drain/last/alpha-latest.sql.gz'
restore_signal signal-drain
note 'Checking newest client against older server majors'
# pg_dump of a newer major dumps older servers; cover that direction
# explicitly instead of building one client image per major.
for smajor in 15 16 17 18 19; do
  [ "$smajor" = "$major" ] && continue
  xsrc="$prefix-xsrc-$smajor"; xtgt="$prefix-xtgt-$smajor"
  containers+=("$xsrc" "$xtgt")
  "$engine" run -d --name "$xsrc" --network "$network" --network-alias "xsrc$smajor" \
    -e POSTGRES_USER=source_admin -e POSTGRES_PASSWORD=server-secret \
    "docker.io/library/postgres:${smajor}-alpine" >/dev/null
  "$engine" run -d --name "$xtgt" --network "$network" --network-alias "xtgt$smajor" \
    -e POSTGRES_USER=target_admin -e POSTGRES_PASSWORD=server-secret \
    "docker.io/library/postgres:${smajor}-alpine" >/dev/null
  wait_for 120 ready_db "$xsrc" source_admin
  wait_for 120 ready_db "$xtgt" target_admin
  "$engine" exec -e PGPASSWORD=server-secret "$xsrc" psql -X -v ON_ERROR_STOP=1 -U source_admin -d postgres -Atc \
    "CREATE DATABASE alpha" >/dev/null
  "$engine" exec -e PGPASSWORD=server-secret "$xsrc" psql -X -v ON_ERROR_STOP=1 -U source_admin -d alpha -Atc \
    "CREATE TABLE public.backup_probe(id integer primary key, payload text); INSERT INTO public.backup_probe VALUES (1, 'client-only-ok')" >/dev/null
  "$engine" exec -e PGPASSWORD=server-secret "$xtgt" psql -X -v ON_ERROR_STOP=1 -U target_admin -d postgres -Atc \
    "CREATE DATABASE alpha" >/dev/null
  runclient "$image" mkdir -p "/work/cross-$smajor-$major"
  runclient -e POSTGRES_HOST="xsrc$smajor" -e POSTGRES_USER=source_admin -e POSTGRES_PASSWORD=server-secret \
    -e POSTGRES_DB=alpha -e BACKUP_DIR="/work/cross-$smajor-$major" "$image" /backup.sh
  runclient -e PGPASSWORD=server-secret "$image" bash -o pipefail -c \
    "gzip -dc /work/cross-$smajor-$major/last/alpha-latest.sql.gz | psql -X -v ON_ERROR_STOP=1 -h xtgt$smajor -U target_admin -d alpha"
  xpayload=$("$engine" exec -e PGPASSWORD=server-secret "$xtgt" psql -X -v ON_ERROR_STOP=1 -U target_admin -d alpha -Atc 'SELECT payload FROM public.backup_probe WHERE id=1')
  [[ $xpayload == client-only-ok ]] || fail "cross-version restore mismatch (server $smajor, client $major)"
done
echo "Smoke passed for PostgreSQL $major"
