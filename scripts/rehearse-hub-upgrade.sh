#!/usr/bin/env bash
# Rehearses docs/hub/maintenance.md against disposable, synthetic hub databases (issues #276, #280).
#
# For each hub binary and each starting schema (10, 12, 17, 19) it copies a fixture, sets the config's
# `backup_before_upgrade` to omitted, false or true, and checks the guide's sequence: `status` for the
# schema before, a manual `backup`, the upgrade by `migrate` and by `serve`, `status` for the schema after,
# and that the snapshot in `pre-upgrade/` exists only when asked for and opens at the old schema. "Unchanged"
# means every column of `points` and `deleted_keys` that the starting schema has. It also checks that a failed
# migration rolls back, that an older hub refuses a newer database without changing it, and the way back: the
# snapshot of an upgraded hub, put back as the guide's Restore says, is served by the older hub again.
#
# Host-only. It reads no real configuration or database, signs and uploads nothing, and touches only the
# empty work directory it is given. Intermediate schemas 12 and 17 are fixtures made by applying this
# checkout's migration files to a schema 10 database; schemas 10 and 19 come from the shipped binaries.
#
#   scripts/rehearse-hub-upgrade.sh <work-dir> <hub-1.0.0> <hub-1.0.2> <hub-1.1.0> <candidate-hub>
#
# Each command that must refuse the newer database has REHEARSE_REFUSAL_DEADLINE seconds (default 60) to exit;
# after that it is stopped and the check fails.
#
# The work directory must not exist yet. The last lines are the aggregate; the exit status is 0 only when
# every check passed.
set -u
umask 077 # a hub refuses a folder or a database that others can open

if [ "$#" -ne 5 ]; then
  echo "usage: $0 <work-dir> <hub-1.0.0> <hub-1.0.2> <hub-1.1.0> <candidate-hub>" >&2
  exit 2
fi
REFUSAL_DEADLINE=${REHEARSE_REFUSAL_DEADLINE:-60}
[[ "$REFUSAL_DEADLINE" =~ ^[1-9][0-9]*$ ]] || { echo "REHEARSE_REFUSAL_DEADLINE must be whole seconds" >&2; exit 2; }
WORK=$1; H100=$2; H102=$3; H110=$4; CAND=$5
ROOT=$(cd "$(dirname "$0")/.." && pwd)
MIG=$ROOT/hub/migrations
[ ! -e "$WORK" ] || { echo "$WORK exists; give an empty new directory" >&2; exit 2; }
mkdir -p "$WORK" && WORK=$(cd "$WORK" && pwd)
for b in "$H100" "$H102" "$H110" "$CAND"; do [ -x "$b" ] || { echo "not executable: $b" >&2; exit 2; }; done
command -v sqlite3 >/dev/null || { echo "sqlite3 is needed" >&2; exit 2; }

PASS=0; FAIL=0; PORT=19100
check() { # description, then a command that succeeds when the check holds
  local what=$1; shift
  if "$@" >/dev/null 2>&1; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL  $what"; fi
}
eq() { [ "$1" = "$2" ]; }
schema_of()  { sqlite3 "$1" 'PRAGMA user_version'; }
points_of()  { sqlite3 "$1" 'SELECT COUNT(*) FROM points'; }
# The columns come from a database at the starting schema, so a later schema may add some but not change or drop
# one. `quote` prints a coordinate or speed exactly, not rounded.
columns_of() { sqlite3 "$1" "SELECT group_concat('quote(' || name || ')', ', ') FROM pragma_table_info('$2')"; }
history_of() { # database, database at the starting schema: a digest of the points and the deletion records
  local table
  for table in points deleted_keys; do
    echo "$table"
    sqlite3 "$1" "SELECT $(columns_of "$2" "$table") FROM $table ORDER BY device_id, ts_ms, source" || echo "unreadable"
  done | shasum -a 256 | cut -c1-16
}
status_of()  { "$1" --config "$2" status | sed -n 's/.*"schema_version":\([0-9a-z]*\),.*/\1/p'; }
latest_of()  { "$1" --config "$2" status | sed -n 's/.*"schema_latest":\([0-9]*\).*/\1/p'; }
config() { # dir, mode, port
  local mode=""
  case $2 in false) mode='backup_before_upgrade = false' ;; true) mode='backup_before_upgrade = true' ;; esac
  printf 'bind = "127.0.0.1:%s"\nlan = false\ndatabase = "%s/trackex.sqlite"\n%s\n' "$3" "$1" "$mode" > "$1/config.toml"
}
start_hub() { # binary, dir: serves until it reports listening; sets HUB_PID
  : >"$2/err.txt" # a line an earlier start wrote must not count
  "$1" --config "$2/config.toml" serve >"$2/out.txt" 2>"$2/err.txt" & HUB_PID=$!
  # `serve` holds the address before it has migrated: from 1.2.0 `status` then says "state":"migrating" with
  # running false, older hubs already say running true. The "listening on" line comes after the migrations.
  local i; for i in $(seq 1 120); do grep -q 'listening on' "$2/err.txt" && break; sleep 0.5; done
}
stop_hub() { # binary, dir: stops the hub start_hub started; sets HUB_EXIT
  kill -TERM "$HUB_PID" 2>/dev/null; wait "$HUB_PID" 2>/dev/null; HUB_EXIT=$?
  # A stopping hub can hold the database for a moment; wait for its lock to go.
  local i; for i in $(seq 1 20); do "$1" --config "$2/config.toml" status 2>/dev/null | grep -q '"running":false' && break; sleep 0.25; done
}
apply_sql() { # database, first, last: apply migration files first..last and set user_version
  local db=$1 first=$2 last=$3 n
  { echo "BEGIN;"
    for n in $(seq "$first" "$last"); do cat "$MIG/$(printf '%04d' "$n")_"*.sql; done
    echo "PRAGMA user_version = $last;"; echo "COMMIT;"; } | sqlite3 "$db"
}

REFUSAL_PID=""
stop_refusal() { # stops the command run_refusal started, if it is still there
  [ -n "$REFUSAL_PID" ] || return 0
  kill -TERM "$REFUSAL_PID" 2>/dev/null
  local i; for i in $(seq 1 20); do kill -0 "$REFUSAL_PID" 2>/dev/null || break; sleep 0.25; done
  kill -KILL "$REFUSAL_PID" 2>/dev/null
  wait "$REFUSAL_PID" 2>/dev/null
  REFUSAL_PID=""
}
trap stop_refusal EXIT
run_refusal() { # binary, dir, command: sets REFUSAL_EXIT, which is "timeout" when it did not exit in time
  "$1" --config "$2/config.toml" "$3" >"$2/out.txt" 2>"$2/err.txt" & REFUSAL_PID=$!
  local until=$((SECONDS + REFUSAL_DEADLINE))
  while kill -0 "$REFUSAL_PID" 2>/dev/null; do
    if [ "$SECONDS" -ge "$until" ]; then stop_refusal; REFUSAL_EXIT=timeout; return; fi
    sleep 0.1
  done
  wait "$REFUSAL_PID"; REFUSAL_EXIT=$?
  REFUSAL_PID=""
}

# ---- fixtures -------------------------------------------------------------------------------------
FIX=$WORK/fixtures; mkdir -p "$FIX/10"
config "$FIX/10" omitted 19000
"$H100" --config "$FIX/10/config.toml" migrate >/dev/null || { echo "1.0.0 migrate failed" >&2; exit 2; }
sqlite3 "$FIX/10/trackex.sqlite" >/dev/null <<'SQL'
INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon, horizontal_accuracy, speed, course, source, event, synthetic, break_before, keep) VALUES
 ('11111111-1111-4111-8111-111111111111', 1780000000000, 0, '2026-05-28', 10.0, 20.0, 5, 1, 0, 'phone', NULL, 0, 1, 1),
 ('11111111-1111-4111-8111-111111111111', 1780000060000, 0, '2026-05-28', 10.0001, 20.0001, 5, 1, 0, 'phone', NULL, 0, 0, 1),
 ('22222222-2222-4222-8222-222222222222', 1780000060000, 0, '2026-05-28', 10.0002, 20.0002, 5, 1, 0, 'watch', NULL, 0, 0, 1);
INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES ('11111111-1111-4111-8111-111111111111', 1770000000000, 'phone');
PRAGMA wal_checkpoint(TRUNCATE);
SQL

SEED_POINTS=$(points_of "$FIX/10/trackex.sqlite"); SEED=$(history_of "$FIX/10/trackex.sqlite" "$FIX/10/trackex.sqlite")
check "the seed has 3 points and 1 deletion record" eq "$SEED_POINTS|$(sqlite3 "$FIX/10/trackex.sqlite" 'SELECT COUNT(*) FROM deleted_keys')" "3|1"
for s in 12 17; do mkdir -p "$FIX/$s"; cp "$FIX/10/trackex.sqlite" "$FIX/$s/"; apply_sql "$FIX/$s/trackex.sqlite" 11 "$s"; done
mkdir -p "$FIX/19"; cp "$FIX/10/trackex.sqlite" "$FIX/19/"; config "$FIX/19" omitted 19000
"$H102" --config "$FIX/19/config.toml" migrate >/dev/null || { echo "1.0.2 migrate failed" >&2; exit 2; }
for s in 10 12 17 19; do
  check "fixture $s has user_version $s" eq "$(schema_of "$FIX/$s/trackex.sqlite")" "$s"
  check "fixture $s keeps the seed points and deletion records" \
    eq "$(history_of "$FIX/$s/trackex.sqlite" "$FIX/10/trackex.sqlite")" "$SEED"
done
echo "fixtures: schema 10 (1.0.0 binary), 12 and 17 (this checkout's migrations on 10), 19 (1.0.2 binary); $SEED_POINTS synthetic points each"

# ---- the matrix -----------------------------------------------------------------------------------
run_case() { # binary label, fixture schema, mode, path
  local bin=$1 label=$2 fix=$3 mode=$4 path=$5
  local dir=$WORK/cases/$label-$fix-$mode-$path db port
  PORT=$((PORT + 1)); port=$PORT
  mkdir -p "$dir"; cp "$FIX/$fix/trackex.sqlite" "$dir/"; db=$dir/trackex.sqlite
  config "$dir" "$mode" "$port"
  local cfg=$dir/config.toml start=$FIX/$fix/trackex.sqlite want latest before after expect_snap=0 snap exit_code
  want=$(history_of "$start" "$start")
  latest=$(latest_of "$bin" "$cfg")
  before=$(status_of "$bin" "$cfg")
  check "$label $fix/$mode/$path: status shows schema $fix before" eq "$before" "$fix"
  # The guide's manual copy, taken first.
  mkdir -p "$dir/manual"; chmod 700 "$dir/manual"
  local manual; manual=$("$bin" --config "$cfg" backup --out "$dir/manual" 2>/dev/null | tail -1)
  check "$label $fix/$mode/$path: manual backup opens at schema $fix with the points and deletion records" \
    eq "$(sqlite3 "$manual" 'PRAGMA integrity_check' 2>&1)|$(schema_of "$manual")|$(history_of "$manual" "$start")" "ok|$fix|$want"
  # The upgrade.
  if [ "$path" = migrate ]; then
    "$bin" --config "$cfg" migrate >"$dir/out.txt" 2>"$dir/err.txt"; exit_code=$?
  else
    start_hub "$bin" "$dir"
    check "$label $fix/$mode/$path: hub reports listening" grep -q 'listening on' "$dir/err.txt"
    after=$("$bin" --config "$cfg" status | grep -o '"running":[a-z]*' | cut -d: -f2)
    check "$label $fix/$mode/$path: status shows the listener up while serving" eq "$after" true
    stop_hub "$bin" "$dir"; exit_code=$HUB_EXIT
  fi
  check "$label $fix/$mode/$path: upgrade exits 0" eq "$exit_code" 0
  after=$(status_of "$bin" "$cfg")
  check "$label $fix/$mode/$path: status shows the latest schema $latest after" eq "$after" "$latest"
  check "$label $fix/$mode/$path: points and deletion records unchanged" eq "$(history_of "$db" "$start")" "$want"
  # The automatic snapshot: only when asked for, and only when a migration was pending.
  [ "$mode" = true ] && [ "$fix" -lt "$latest" ] && expect_snap=1
  snap=$(ls "$dir/pre-upgrade" 2>/dev/null | grep -c 'sqlite$')
  check "$label $fix/$mode/$path: $expect_snap automatic snapshot(s)" eq "$snap" "$expect_snap"
  if [ "$expect_snap" = 1 ]; then
    local f; f=$(ls "$dir/pre-upgrade"/*.sqlite | head -1)
    check "$label $fix/$mode/$path: snapshot opens at schema $fix with the points and deletion records" \
      eq "$(sqlite3 "$f" 'PRAGMA integrity_check' 2>&1)|$(schema_of "$f")|$(history_of "$f" "$start")" "ok|$fix|$want"
  fi
  printf '%-7s schema %-2s -> %-2s  flag %-7s %-7s snapshots %s\n' "$label" "$before" "$after" "$mode" "$path" "$snap"
}

for spec in "1.0.2:$H102" "1.1.0:$H110" "cand:$CAND"; do
  label=${spec%%:*}; bin=${spec#*:}
  for fix in 10 12 17 19; do
    for mode in omitted false true; do
      for path in migrate serve; do run_case "$bin" "$label" "$fix" "$mode" "$path"; done
    done
  done
done
# 1.0.0 upgrades nothing here (its schema is 10), but it must read its own fixture.
mkdir -p "$WORK/cases/100"; cp "$FIX/10/trackex.sqlite" "$WORK/cases/100/"; config "$WORK/cases/100" omitted 19090
check "1.0.0 status reads schema 10 and latest 10" eq "$(status_of "$H100" "$WORK/cases/100/config.toml")|$(latest_of "$H100" "$WORK/cases/100/config.toml")" "10|10"

# ---- a failed migration rolls back; a newer database is refused ------------------------------------
fail=$WORK/cases/failed-migration; mkdir -p "$fail"; cp "$FIX/19/trackex.sqlite" "$fail/"; config "$fail" true 19091
sqlite3 "$fail/trackex.sqlite" 'CREATE VIEW store_mark AS SELECT 1 AS singleton'   # makes migration 20 fail
"$CAND" --config "$fail/config.toml" migrate >"$fail/out.txt" 2>"$fail/err.txt"; code=$?
check "failed migration exits non-zero (exit $code)" test "$code" -ne 0
check "failed migration leaves schema 19, the points and the deletion records" \
  eq "$(schema_of "$fail/trackex.sqlite")|$(history_of "$fail/trackex.sqlite" "$FIX/10/trackex.sqlite")" "19|$SEED"
check "failed migration keeps the snapshot it took first" test "$(ls "$fail/pre-upgrade" | grep -c 'sqlite$')" -eq 1
echo "failed migration: exit $code, $(tr '\n' ' ' < "$fail/err.txt" | cut -c1-200)"

newer=$WORK/cases/newer; mkdir -p "$newer"; cp "$FIX/19/trackex.sqlite" "$newer/"; config "$newer" omitted 19092
"$CAND" --config "$newer/config.toml" migrate >/dev/null 2>&1
sum=$(shasum -a 256 "$newer/trackex.sqlite" | cut -c1-16)
for spec in "1.0.2:$H102" "1.1.0:$H110"; do
  label=${spec%%:*}; bin=${spec#*:}
  for cmd in migrate serve; do
    run_refusal "$bin" "$newer" "$cmd"; code=$REFUSAL_EXIT
    check "$label $cmd refuses the newer schema (exit $code)" test "$code" != 0 -a "$code" != timeout
    check "$label $cmd names the newer schema" grep -q "newer than this hub supports" "$newer/err.txt"
    check "$label $cmd leaves the database byte-identical" eq "$(shasum -a 256 "$newer/trackex.sqlite" | cut -c1-16)" "$sum"
    echo "$label $cmd on the newer schema: exit $code, $(tr '\n' ' ' < "$newer/err.txt" | cut -c1-140)"
  done
done

# ---- the way back: the older hub on the snapshot the upgrade took ----------------------------------
pin_of() { sed -n 's/.*tls_pin \([0-9a-f]\{64\}\).*/\1/p' "$1/err.txt" | head -1; }
rollback_case() { # older binary, label
  local old=$1 label=$2 dir=$WORK/cases/rollback-$2 pin snap suffix
  PORT=$((PORT + 1))
  mkdir -p "$dir"; cp "$FIX/19/trackex.sqlite" "$dir/"; config "$dir" true "$PORT"
  # The older hub runs first, so the certificate is the one its phones have pinned.
  start_hub "$old" "$dir"; pin=$(pin_of "$dir"); stop_hub "$old" "$dir"
  check "$label rollback: the older hub shows a certificate pin" test -n "$pin"
  start_hub "$CAND" "$dir"; stop_hub "$CAND" "$dir"
  check "$label rollback: the upgrade reached the latest schema" \
    eq "$(schema_of "$dir/trackex.sqlite")" "$(latest_of "$CAND" "$dir/config.toml")"
  snap=$(ls "$dir/pre-upgrade"/*.sqlite 2>/dev/null | head -1)
  check "$label rollback: the upgrade left a snapshot" test -n "$snap"
  # The guide's Restore: the database and its side files go aside together, then the copy takes its place.
  mkdir "$dir/replaced"
  for suffix in '' -wal -shm; do [ ! -e "$dir/trackex.sqlite$suffix" ] || mv "$dir/trackex.sqlite$suffix" "$dir/replaced/"; done
  install -m 0600 "$snap" "$dir/trackex.sqlite"
  start_hub "$old" "$dir"
  check "$label rollback: the older hub listens on the snapshot" grep -q 'listening on' "$dir/err.txt"
  check "$label rollback: the certificate is the one the phones pinned" eq "$(pin_of "$dir")" "$pin"
  stop_hub "$old" "$dir"
  check "$label rollback: the older hub stops with exit 0" eq "$HUB_EXIT" 0
  check "$label rollback: schema 19 with the points and deletion records" \
    eq "$(schema_of "$dir/trackex.sqlite")|$(history_of "$dir/trackex.sqlite" "$FIX/10/trackex.sqlite")" "19|$SEED"
  echo "$label on the snapshot of an upgraded hub: exit $HUB_EXIT, schema $(schema_of "$dir/trackex.sqlite")"
}
rollback_case "$H102" 1.0.2
rollback_case "$H110" 1.1.0

echo "aggregate: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
