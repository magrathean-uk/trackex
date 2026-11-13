#!/usr/bin/env bash
# Checks tools/e2e/ui-test.sh without booting a simulator (DEC-021): static checks of the xcodebuild flags,
# defaults and traps, then runs of the script against stand-ins for xcrun, xcodebuild, xcodegen, sysctl
# and the hub that record every call. Covers the start gate (exit 75), build before boot, erase only on
# request or after creation, the overall timeout, INT, TERM and HUP, and the peak-load cap.
# shellcheck disable=SC2034  # variables set here are read inside the eval'd expect strings
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
SCRIPT="$ROOT/tools/e2e/ui-test.sh"
if [ -z "${CLEAN_DEV_BUILDS:-}" ]; then
  echo "error: CLEAN_DEV_BUILDS is not set; build output must go under \$CLEAN_DEV_BUILDS/trackex" >&2
  exit 2
fi
mkdir -p "$CLEAN_DEV_BUILDS/trackex/e2e"
failures=0
pass() { echo "ok   $1"; }
fail() { echo "FAIL $1" >&2; failures=$((failures + 1)); }
expect() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

# Static checks.
bash -n "$SCRIPT" && pass "ui-test.sh parses" || fail "ui-test.sh does not parse"
src="$(cat "$SCRIPT")"
count() { grep -cF -- "$1" "$SCRIPT"; }
expect "both xcodebuild calls disable parallel testing" '[ "$(count "-parallel-testing-enabled NO")" -eq 2 ]'
expect "both xcodebuild calls cap simulator destinations at 1" \
  '[ "$(count "-maximum-concurrent-test-simulator-destinations 1")" -eq 2 ]'
for flag in "-test-timeouts-enabled YES" "-default-test-execution-time-allowance 120" \
  "-maximum-test-execution-time-allowance 300"; do
  expect "test call passes $flag" \
    "awk '/test-without-building/,/\|\| status=/' \"\$SCRIPT\" | grep -qF -- \"$flag\""
done
expect "build-for-testing carries no test timeouts" \
  "! awk '/build-for-testing \\\\/,/-quiet/' \"\$SCRIPT\" | grep -qF -- '-test-timeouts-enabled'"
expect "defaults: timeout 900, max load 30, start load 12" \
  '[[ "$src" == *'"'"'TRACKEX_UI_TIMEOUT:-900}'"'"'* && "$src" == *'"'"'TRACKEX_UI_MAX_LOAD:-30}'"'"'* && "$src" == *'"'"'TRACKEX_UI_START_LOAD:-12}'"'"'* ]]'
for sig in EXIT INT TERM HUP; do
  expect "trap covers $sig" "grep -qE '^trap .* $sig\$' \"\$SCRIPT\""
done
expect "erase appears once, inside the fresh-or-created branch" \
  '[ "$(grep -c "simctl erase" "$SCRIPT")" -eq 1 ] && grep -B3 "simctl erase" "$SCRIPT" | grep -qF "\"\$FRESH\" = 1 ] || [ \"\$created\" = 1 ]"'
expect "boot waits with bootstatus -b" 'grep -qF "simctl bootstatus \"\$udid\" -b" "$SCRIPT"'

# Stand-ins. Each run gets its own directory: calls.log records every call in order.
UDID=11111111-2222-3333-4444-555555555555
OTHER=99999999-8888-7777-6666-555555555555
base="$(mktemp -d "$CLEAN_DEV_BUILDS/trackex/e2e/ui-static.XXXXXX")"
trap 'rm -rf "$base"' EXIT
mkdir -p "$base/bin"
cat >"$base/bin/xcrun" <<'SH'
#!/usr/bin/env bash
echo "xcrun $*" >>"$STUB/calls.log"
[ "$1" = simctl ] || exit 1
case "$2 $3" in
  "list devices")
    echo "== Devices =="
    echo "-- iOS 27.2 --"
    if [ "$4" = available ]; then
      [ ! -f "$STUB/has-device" ] || echo "    trackex-ui-test ($STUB_UDID) (Shutdown)"
    else
      while read -r u; do echo "    iPhone 17 ($u) (Booted)"; done <"$STUB/booted"
    fi ;;
  "list runtimes") echo '{"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-2"}]}' ;;
  create*) touch "$STUB/has-device"; echo "$STUB_UDID" ;;
  boot*) echo "$3" >>"$STUB/booted" ;;
  shutdown*) grep -vxF "$3" "$STUB/booted" >"$STUB/booted.new"; mv "$STUB/booted.new" "$STUB/booted" ;;
esac
exit 0
SH
cat >"$base/bin/xcodebuild" <<'SH'
#!/usr/bin/env bash
echo "xcodebuild $*" >>"$STUB/calls.log"
echo $$ >"$STUB/xcodebuild.pid"
[ -z "${STUB_LOAD_AFTER:-}" ] || echo "$STUB_LOAD_AFTER" >"$STUB/load"
case "${STUB_XCB:-ok}" in
  hang) exec sleep 300 ;;
  fail) exit 65 ;;
esac
exit 0
SH
cat >"$base/bin/xcodegen" <<'SH'
#!/usr/bin/env bash
echo "xcodegen $*" >>"$STUB/calls.log"
SH
cat >"$base/bin/sysctl" <<'SH'
#!/usr/bin/env bash
echo "{ $(cat "$STUB/load") 1.00 1.00 }"
SH
# The hub stand-in exits at start, so a run ends right after the device boots.
cat >"$base/bin/hub" <<'SH'
#!/usr/bin/env bash
echo "hub $*" >>"$STUB/calls.log"
exit 1
SH
chmod +x "$base/bin/"*

n=0
# setup <load> <device present 0|1> [booted udid...]: a fresh stand-in state in $STUB.
setup() {
  n=$((n + 1))
  STUB="$base/run$n"
  mkdir -p "$STUB/builds"
  echo "$1" >"$STUB/load"
  [ "$2" = 0 ] || touch "$STUB/has-device"
  shift 2
  : >"$STUB/booted"
  for u in "$@"; do echo "$u" >>"$STUB/booted"; done
  : >"$STUB/calls.log"
}
# The script runs with default signal dispositions (a background job would otherwise ignore INT).
launch() {
  exec env PATH="$base/bin:$PATH" STUB="$STUB" STUB_UDID="$UDID" CLEAN_DEV_BUILDS="$STUB/builds" \
    TRACKEX_HUB_BIN="$base/bin/hub" "$@" \
    perl -e '$SIG{$_} = "DEFAULT" for qw(INT TERM HUP); exec @ARGV' bash "$SCRIPT"
}
run() { out="$(launch "$@" 2>&1)"; status=$?; }
line_of() { grep -nF -- "$1" "$STUB/calls.log" | head -n 1 | cut -d: -f1; }
has() { grep -qF -- "$1" "$STUB/calls.log"; }
said() { [[ "$out" == *"$1"* ]]; }
xcb_dead() { ! kill -0 "$(cat "$STUB/xcodebuild.pid")" 2>/dev/null; }
shut_down() { has "simctl shutdown $UDID" && ! grep -qxF "$UDID" "$STUB/booted"; }

# Start gate.
setup 1.00 1 "$OTHER"
run
expect "refuses with exit 75 when another simulator is booted" \
  '[ "$status" -eq 75 ] && said "another simulator is booted ($OTHER)" && ! has xcodebuild && ! has "simctl boot "'
setup 13.50 1
run
expect "refuses with exit 75 when the 1-minute load is above 12" \
  '[ "$status" -eq 75 ] && said "load 13.50 is above TRACKEX_UI_START_LOAD 12" && ! has xcodebuild'
setup 5.00 1
run TRACKEX_UI_START_LOAD=4
expect "TRACKEX_UI_START_LOAD lowers the start limit" '[ "$status" -eq 75 ]'
setup 1.00 1 "$UDID"
run
expect "the script's own booted device does not block the start, and is reused without a second boot" \
  '[ "$status" -ne 75 ] && has "build-for-testing" && ! has "simctl boot " && has "simctl bootstatus $UDID -b" && shut_down'

# A prepared device: build first, one boot, bootstatus, no erase, shut down on the failure path.
setup 1.00 1
run
b="$(line_of build-for-testing)"; boot="$(line_of "simctl boot $UDID")"; st="$(line_of "simctl bootstatus $UDID -b")"
expect "build-for-testing runs before the boot" '[ -n "$b" ] && [ -n "$boot" ] && [ "$b" -lt "$boot" ]'
expect "bootstatus -b follows the boot" '[ -n "$st" ] && [ "$st" -gt "$boot" ]'
expect "the device boots once" '[ "$(grep -c "simctl boot $UDID" "$STUB/calls.log")" -eq 1 ]'
expect "a prepared device is not erased" '! has "simctl erase"'
expect "a prepared device gets its app and Keychain cleared" \
  'has "simctl uninstall $UDID com.magrathean.trackex" && has "simctl keychain $UDID reset"'
expect "build-for-testing passes the no-parallel flags" \
  'grep "build-for-testing" "$STUB/calls.log" | grep -qF -- "-parallel-testing-enabled NO -maximum-concurrent-test-simulator-destinations 1"'
expect "a failure after boot exits 1, prints the peak and shuts the device down" \
  '[ "$status" -eq 1 ] && said "hub exited at start" && said "ui-test: peak load 1.00" && shut_down'

setup 1.00 1
run TRACKEX_UI_FRESH=1
expect "TRACKEX_UI_FRESH=1 erases after the build and before the boot" \
  '[ "$(line_of build-for-testing)" -lt "$(line_of "simctl erase $UDID")" ] && [ "$(line_of "simctl erase $UDID")" -lt "$(line_of "simctl boot $UDID")" ]'
setup 1.00 0
run
expect "a device created now is erased and booted once" \
  'has "simctl create trackex-ui-test" && has "simctl erase $UDID" && [ "$(grep -c "simctl boot $UDID" "$STUB/calls.log")" -eq 1 ]'

# A failed build: no boot, still a shutdown and a peak line.
setup 1.00 1
run STUB_XCB=fail
expect "a failed build exits 1 without booting and still shuts down" \
  '[ "$status" -eq 1 ] && said "xcodebuild build-for-testing" && ! has "simctl boot " && has "simctl shutdown $UDID" && said "ui-test: peak load"'

# Overall timeout: xcodebuild hangs and is killed.
setup 1.00 1
started=$SECONDS
run STUB_XCB=hang TRACKEX_UI_TIMEOUT=2
expect "the overall timeout exits 124 and kills xcodebuild" \
  '[ "$status" -eq 124 ] && said "overall timeout of 2 s" && said "stopping xcodebuild" && xcb_dead && [ $((SECONDS - started)) -lt 30 ]'
expect "the timeout path shuts the device down and prints the peak" 'shut_down && said "ui-test: peak load"'

# Signals while xcodebuild runs.
for pair in INT:130 TERM:143 HUP:129; do
  sig="${pair%%:*}" want="${pair##*:}"
  setup 1.00 1
  launch STUB_XCB=hang >"$STUB/out" 2>&1 &
  pid=$!
  for _ in $(seq 1 100); do [ -s "$STUB/xcodebuild.pid" ] && break; sleep 0.1; done
  kill -s "$sig" "$pid"
  for _ in $(seq 1 300); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  if kill -0 "$pid" 2>/dev/null; then
    pkill -KILL -P "$pid"
    kill -KILL "$pid"
    fail "$sig: the script was still running 30 s after the signal"
  fi
  wait "$pid"
  status=$?
  out="$(cat "$STUB/out")"
  expect "$sig exits $want, kills xcodebuild and shuts the device down" \
    '[ "$status" -eq "$want" ] && xcb_dead && has "simctl shutdown $UDID" && said "ui-test: peak load"'
done

# Peak-load cap: the load rises to 31 during the build.
setup 1.00 1
run STUB_LOAD_AFTER=31.00
expect "a peak above 30 is reported as a failure" \
  'said "ui-test: peak load 31.00" && said "FAIL: peak load 31.00 exceeds TRACKEX_UI_MAX_LOAD 30" && [ "$status" -ne 0 ]'
setup 1.00 1
run STUB_LOAD_AFTER=31.00 TRACKEX_UI_MAX_LOAD=40
expect "TRACKEX_UI_MAX_LOAD raises the cap" 'said "ui-test: peak load 31.00" && ! said "exceeds"'
setup 1.00 1
run
expect "a calm run reports no peak failure" '! said "exceeds"'

if [ "$failures" -ne 0 ]; then echo "$failures check(s) failed" >&2; exit 1; fi
echo "all ui-test static checks passed"
