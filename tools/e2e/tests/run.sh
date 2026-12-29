#!/usr/bin/env bash
# Tests for tools/e2e: day-check.sh against a scratch hub with a stand-in op-cached (pass, every failure
# path, nothing written, bearer never printed), the TrackexE2E commands' own input checks (test_commands.py), and
# the e2e-upload.sh checks failing on seeded faults.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
if [ -z "${CLEAN_DEV_BUILDS:-}" ]; then
  echo "error: CLEAN_DEV_BUILDS is not set; build output must go under \$CLEAN_DEV_BUILDS/trackex" >&2
  exit 2
fi
BUILD="$CLEAN_DEV_BUILDS/trackex"
mkdir -p "$BUILD/e2e"
failures=0
pass() { echo "ok   $1"; }
fail() { echo "FAIL $1" >&2; failures=$((failures + 1)); }

CARGO_TARGET_DIR="$BUILD/hub-target" cargo build --quiet --manifest-path "$ROOT/hub/Cargo.toml" --bin trackex-hub \
  || { echo "hub build failed" >&2; exit 1; }
swift build --package-path "$ROOT" --scratch-path "$BUILD/spm" --product TrackexE2E >"$BUILD/e2e/tests-build.log" 2>&1 \
  || { tail -n 40 "$BUILD/e2e/tests-build.log" >&2; exit 1; }
export TRACKEX_HUB_BIN="$BUILD/hub-target/debug/trackex-hub"
export TRACKEX_E2E_BIN
TRACKEX_E2E_BIN="$(swift build --package-path "$ROOT" --scratch-path "$BUILD/spm" --show-bin-path)/TrackexE2E"

work="$(mktemp -d "$BUILD/e2e/tests.XXXXXX")"
hub_pid=""
cleanup() {
  if [ -n "$hub_pid" ]; then kill "$hub_pid" 2>/dev/null; wait "$hub_pid" 2>/dev/null; fi
  rm -rf "$work"
}
trap cleanup EXIT

if python3 -I -B "$ROOT/tools/e2e/tests/test_commands.py"; then
  pass "TrackexE2E command checks"
else
  fail "TrackexE2E command checks"
fi

# Scratch hub on a free loopback port.
port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
mkdir -p "$work/hub"
chmod 700 "$work/hub"  # serve refuses a data directory open to other users, whatever the umask
printf 'bind = "127.0.0.1:%s"\ndatabase = "%s"\n' "$port" "$work/hub/trackex.sqlite" >"$work/hub.toml"
"$TRACKEX_HUB_BIN" --config "$work/hub.toml" serve >"$work/hub.log" 2>&1 &
hub_pid=$!
for _ in $(seq 1 200); do grep -q "listening on" "$work/hub.log" 2>/dev/null && break; sleep 0.05; done
grep -q "listening on" "$work/hub.log" || { echo "scratch hub did not start" >&2; cat "$work/hub.log" >&2; exit 1; }

day="$("$TRACKEX_E2E_BIN" seed-day --hub "$TRACKEX_HUB_BIN" --config "$work/hub.toml" --work "$work/seed")" \
  || { echo "seeding the day failed" >&2; exit 1; }

# Stand-in op-cached: op://<vault>/<item>/<field> reads $OP_FAKE_DIR/<field> for the known item only.
mkdir -p "$work/bin" "$work/op-wrong-pin"
cat >"$work/bin/op-cached" <<'SH'
#!/usr/bin/env bash
case "$1" in op://test/hub-tool/*) ;; *) echo "item not found" >&2; exit 1 ;; esac
cat "$OP_FAKE_DIR/${1##*/}"
SH
chmod +x "$work/bin/op-cached"
cp "$work/seed/op/hub_url" "$work/seed/op/bearer" "$work/op-wrong-pin/"
printf '%064d' 0 >"$work/op-wrong-pin/tls_pin"
export PATH="$work/bin:$PATH"
export OP_FAKE_DIR="$work/seed/op"
bearer="$(cat "$work/seed/op/bearer")"

# The hub's own data: points, deletion keys, invitations and device bearers. A read may slide a bearer's
# expiry or fill the geometry cache on the hub; those are the hub's bookkeeping, not writes by the tool.
snapshot() {
  local rows
  rows="$(sqlite3 "$work/hub/trackex.sqlite" "SELECT * FROM points ORDER BY id; SELECT * FROM deleted_keys;
    SELECT * FROM invitations; SELECT device_id, bearer_hash, previous_bearer_hash, revoked_ms FROM devices;")" \
    && [ -n "$rows" ] || { echo "unreadable"; return; }
  printf '%s' "$rows" | shasum -a 256
}
mkdir -p "$work/cwd"
export TRACKEX_DAYCHECK_ITEM=op://test/hub-tool
export TRACKEX_DAYCHECK_ROUTE=api  # these checks cover the API route; the database route has test_day_check_db.py
before="$(snapshot)"

# check <name> <expected exit> <expected text> <day-check args...>
check() {
  local name="$1" want="$2" text="$3"
  shift 3
  local out status
  out="$(cd "$work/cwd" && "$ROOT/tools/e2e/day-check.sh" "$@" 2>&1)"
  status=$?
  if [ "$status" -ne "$want" ]; then fail "$name: exit $status, expected $want: $out"; return; fi
  case "$out" in *"$text"*) ;; *) fail "$name: output lacks '$text': $out"; return ;; esac
  case "$out" in *"$bearer"*) fail "$name: output contains the bearer"; return ;; esac
  pass "$name"
}

check "day-check passes a clean day" 0 "stay outside 1 zone(s)" "$day" --zones "$work/seed/zones-clear.json"
check "day-check fails a day without points" 1 "has no points" 2026-06-09 --zones "$work/seed/zones-clear.json"
check "day-check fails a point inside a zone" 1 "point(s) lie inside zone 1" "$day" --zones "$work/seed/zones-point.json"
check "day-check fails a line entering a zone" 1 "line(s) at level 0 enter zone 1" "$day" --zones "$work/seed/zones-line.json"
out="$("$ROOT/tools/e2e/day-check.sh" "$day" --zones "$work/seed/zones-line.json" 2>&1)"
case "$out" in *"lie inside"*) fail "line zone also reported a point inside: $out" ;; *) pass "line zone holds no point" ;; esac
for level in 1 2 3; do
  case "$out" in *"level $level enter"*) pass "line check covers level $level" ;; *) fail "level $level not checked: $out" ;; esac
done
check "day-check rejects a missing --zones" 2 "usage" "$day"
check "day-check rejects a bad date" 2 "usage" 2026-6-1 --zones "$work/seed/zones-clear.json"
check "day-check rejects an invalid zones file" 2 "zones file" "$day" --zones "$work/hub.toml"
TRACKEX_DAYCHECK_ITEM="" check "day-check needs a 1Password item on the API route" 2 "set TRACKEX_DAYCHECK_ITEM" \
  "$day" --zones "$work/seed/zones-clear.json"
TRACKEX_DAYCHECK_ITEM=op://test/missing check "day-check fails when op-cached has no item" 1 \
  "op-cached could not read" "$day" --zones "$work/seed/zones-clear.json"
OP_FAKE_DIR="$work/op-wrong-pin" check "day-check refuses a hub with another certificate" 1 "pinMismatch" \
  "$day" --zones "$work/seed/zones-clear.json"
if [ "$before" != unreadable ] && [ "$(snapshot)" = "$before" ]; then pass "day-check left the hub's data unchanged"; else fail "hub data changed"; fi
if [ -z "$(ls -A "$work/cwd")" ]; then pass "day-check wrote no file"; else fail "day-check wrote files: $(ls -A "$work/cwd")"; fi

# e2e-upload.sh: usage, and each check fails on a seeded fault.
"$ROOT/tools/e2e/e2e-upload.sh" --bogus >/dev/null 2>&1
if [ $? -eq 2 ]; then pass "e2e-upload rejects an unknown flag"; else fail "e2e-upload accepted --bogus"; fi
"$ROOT/tools/e2e/e2e-upload.sh" "" >/dev/null 2>&1
if [ $? -eq 2 ]; then pass "e2e-upload rejects an empty argument"; else fail "e2e-upload accepted an empty argument"; fi
"$ROOT/tools/e2e/e2e-upload.sh" --deletions --deletions >/dev/null 2>&1
if [ $? -eq 2 ]; then pass "e2e-upload rejects a repeated flag"; else fail "e2e-upload accepted --deletions twice"; fi
fault() {
  local name="$1" value="$2" text="$3"
  shift 3
  local out status kept
  out="$(TRACKEX_E2E_FAULT="$value" "$ROOT/tools/e2e/e2e-upload.sh" "$@" 2>&1)"
  status=$?
  kept="$(printf '%s\n' "$out" | sed -n 's/^e2e-upload: failed; scratch kept at //p')"
  [ -n "$kept" ] && case "$kept" in "$BUILD/e2e/run."*) rm -rf "$kept" ;; esac
  if [ "$status" -eq 1 ] && [[ "$out" == *"$text"* ]]; then pass "$name"; else fail "$name: exit $status: $out"; fi
}
fault "upload fails when the hub holds an extra point" extra-hub-point "hub holds 10001 points, expected exactly 10000"
fault "deletions fail when the deleted day has a point" resurrect-day "points of deleted day" --deletions
fault "deletions fail when the circle has a point" resurrect-area "points inside the deleted circle" --deletions
fault "deletions fail when an unaffected point left both stores" lose-survivor "782 points, expected 783" --deletions

if [ "$failures" -ne 0 ]; then echo "$failures test(s) failed" >&2; exit 1; fi
echo "all tools/e2e tests passed"
