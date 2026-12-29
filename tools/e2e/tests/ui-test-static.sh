#!/usr/bin/env bash
# Checks tools/e2e/ui-test.sh without booting a simulator (DEC-021): static checks of the xcodebuild flags,
# defaults and traps, then runs of the script against stand-ins for xcrun, xcodebuild, xcodegen, sysctl
# and the hub that record every call. Covers build before boot, erase only on request or after creation,
# the overall timeout, INT, TERM and HUP, and the peak-load cap. DEC-022: the warm-up after boot (settle
# limit, 30 s checks, settle timeout with exit 75, nothing touches the device before it settles), the boot
# peak and settle lines, the cap from settle only, and the process sampler. DEC-023: the simulator gate
# right before the boot (no start refusal, 60 s checks, gate timeout with exit 75 and no boot, the recheck
# after the boot, waiting outside the overall timeout, phase wait in load.txt); since DEC-063 the
# other-simulator wait applies only with TRACKEX_UI_EXCLUSIVE=1, and by default other simulators are ignored. DEC-025: the fixed
# TRACKEX_UI_WARMUP_MIN wait after bootstatus (default 300 s in 30 s steps, no load decision during it, the
# settle timeout counted from its end, the boot peak including it, the recheck for another simulator).
# A `sleep` stand-in shortens the 30 s warm-up steps to $STUB_STEP_SLEEP (default 0.02 s), logs them, steps
# the load through $STUB/seq and brings up the simulators in $STUB/warm-also (once); it shortens the 60 s
# gate checks to $STUB_WAIT_SLEEP (default 0.02 s), logs them and applies the next action from $STUB/wseq
# (`load:N` sets the load, `clear` shuts every other simulator down, `-` nothing).
# Runs set TRACKEX_UI_WARMUP_MIN=0 unless they say otherwise; `warmup_env=()` runs with the default.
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
expect "the test call collects no diagnostics, and the build call is left as it was" \
  "awk '/test-without-building/,/\|\| status=/' \"\$SCRIPT\" | grep -qF -- '-collect-test-diagnostics never' && [ \"\$(count '-collect-test-diagnostics')\" -eq 1 ]"
expect "build-for-testing carries no test timeouts" \
  "! awk '/build-for-testing \\\\/,/-quiet/' \"\$SCRIPT\" | grep -qF -- '-test-timeouts-enabled'"
expect "defaults: timeout 1500, max load 30, start load 12" \
  '[[ "$src" == *'"'"'TRACKEX_UI_TIMEOUT:-1500}'"'"'* && "$src" == *'"'"'TRACKEX_UI_MAX_LOAD:-30}'"'"'* && "$src" == *'"'"'TRACKEX_UI_START_LOAD:-12}'"'"'* ]]'
for sig in EXIT INT TERM HUP; do
  expect "trap covers $sig" "grep -qE '^trap .* $sig\$' \"\$SCRIPT\""
done
expect "erase appears once, inside the fresh-or-created branch" \
  '[ "$(grep -c "simctl erase" "$SCRIPT")" -eq 1 ] && grep -B3 "simctl erase" "$SCRIPT" | grep -qF "\"\$FRESH\" = 1 ] || [ \"\$created\" = 1 ]"'
expect "boot waits with bootstatus -b" 'grep -qF "simctl bootstatus \"\$udid\" -b" "$SCRIPT"'
expect "defaults: settle load 12, settle timeout 600" \
  '[[ "$src" == *'"'"'TRACKEX_UI_SETTLE_LOAD:-12}'"'"'* && "$src" == *'"'"'TRACKEX_UI_SETTLE_TIMEOUT:-600}'"'"'* ]]'
expect "the settle step checks every 30 s" "awk '/^# 4c. Settle/,/^done\$/' \"\$SCRIPT\" | grep -qxF '  sleep 30'"
expect "default fixed warm-up TRACKEX_UI_WARMUP_MIN 300 s, validated as whole seconds" \
  '[[ "$src" == *'"'"'WARMUP_MIN="${TRACKEX_UI_WARMUP_MIN:-300}"'"'"'* ]] && grep -qF "[[ \"\$WARMUP_MIN\" =~ ^[0-9]+\$ ]]" "$SCRIPT"'
expect "the fixed warm-up steps at most 30 s and reads no load" \
  "awk '/^fixed_warm_up\\(\\)/,/^}\$/' \"\$SCRIPT\" | grep -qxF '    step=30' && ! awk '/^fixed_warm_up\\(\\)/,/^}\$/' \"\$SCRIPT\" | grep -qE 'load1|SETTLE_LOAD'"
expect "the fixed warm-up follows bootstatus and the settle check follows it" \
  '[ "$(grep -n "simctl bootstatus \"\$udid\" -b" "$SCRIPT" | cut -d: -f1)" -lt "$(grep -n "fixed_warm_up && break" "$SCRIPT" | cut -d: -f1)" ] && [ "$(grep -n "fixed_warm_up && break" "$SCRIPT" | cut -d: -f1)" -lt "$(grep -n "^# 4c. Settle" "$SCRIPT" | cut -d: -f1)" ]'
expect "the process sampler matches simruntime or CoreSimulator into procs.txt" \
  'grep -qF "/simruntime|CoreSimulator/" "$SCRIPT" && grep -qF "\"\$work/procs.txt\"" "$SCRIPT"'
for name in "ui-test: boot peak" "ui-test: settled at" "ui-test: peak load"; do
  expect "prints '$name'" "grep -qF \"$name\" \"\$SCRIPT\""
done
expect "default gate timeout 3600 s, validated as whole seconds" \
  '[[ "$src" == *'"'"'TRACKEX_UI_GATE_TIMEOUT:-3600}'"'"'* ]] && grep -qF "[[ \"\$GATE_TIMEOUT\" =~ ^[0-9]+\$ ]]" "$SCRIPT"'
for name in "ui-test: waiting for the simulator (" "ui-test: another simulator came up; shutting down and waiting"; do
  expect "prints '$name'" "grep -qF \"$name\" \"\$SCRIPT\""
done
expect "the simulator gate checks every 60 s" \
  "awk '/^wait_for_simulator\\(\\)/,/^}\$/' \"\$SCRIPT\" | grep -qxF '    sleep 60 &'"
expect "no exit 75 before the build step" \
  "! awk '/^# 3\\. Build/ { exit } { print }' \"\$SCRIPT\" | grep -qF 'exit 75'"
expect "the gate comes after the build and before simctl boot" \
  '[ "$(grep -n "^# 3\. Build" "$SCRIPT" | cut -d: -f1)" -lt "$(grep -n "^wait_for_simulator() {" "$SCRIPT" | cut -d: -f1)" ] && [ "$(grep -n "^wait_for_simulator() {" "$SCRIPT" | cut -d: -f1)" -lt "$(grep -n "simctl boot \"\$udid\"" "$SCRIPT" | cut -d: -f1)" ]'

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
  "list runtimes") echo '{"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-10"},{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-2"}]}' ;;
  create*) touch "$STUB/has-device"; echo "$STUB_UDID" ;;
  bootstatus*) [ "${STUB_BOOTSTATUS:-ok}" != hang ] || exec sleep 300 ;;
  boot*)
    echo "$3" >>"$STUB/booted"
    # STUB_LOAD_BOOT: the load the boot causes.
    [ -z "${STUB_LOAD_BOOT:-}" ] || { echo "$STUB_LOAD_BOOT" >"$STUB/load.new"; mv "$STUB/load.new" "$STUB/load"; }
    # boot-also: another simulator comes up during this boot (once).
    [ ! -f "$STUB/boot-also" ] || { cat "$STUB/boot-also" >>"$STUB/booted"; rm "$STUB/boot-also"; } ;;
  shutdown*) grep -vxF "$3" "$STUB/booted" >"$STUB/booted.new"; mv "$STUB/booted.new" "$STUB/booted" ;;
esac
exit 0
SH
cat >"$base/bin/xcodebuild" <<'SH'
#!/usr/bin/env bash
echo "xcodebuild $*" >>"$STUB/calls.log"
echo $$ >"$STUB/xcodebuild.pid"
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
# The hub stand-in exits at start, so a run ends right after the device settles. STUB_LOAD_HUB sets the
# load at that point, after settle.
cat >"$base/bin/hub" <<'SH'
#!/usr/bin/env bash
echo "hub $*" >>"$STUB/calls.log"
[ -z "${STUB_LOAD_HUB:-}" ] || { echo "$STUB_LOAD_HUB" >"$STUB/load.new"; mv "$STUB/load.new" "$STUB/load"; }
exit 1
SH
# sleep 30 is a warm-up step (fixed wait or settle check): logged, shortened to $STUB_STEP_SLEEP, the
# simulators in $STUB/warm-also come up (once) and the next load from $STUB/seq (if any) applies.
# sleep 60 is the simulator gate check: logged, shortened, and the next action from $STUB/wseq applies.
cat >"$base/bin/sleep" <<'SH'
#!/usr/bin/env bash
if [ "$*" = 60 ]; then
  echo "sleep 60" >>"$STUB/calls.log"
  if [ -s "$STUB/wseq" ]; then
    action="$(head -n 1 "$STUB/wseq")"
    tail -n +2 "$STUB/wseq" >"$STUB/wseq.new"
    mv "$STUB/wseq.new" "$STUB/wseq"
    case "$action" in
      load:*) echo "${action#load:}" >"$STUB/load.new"; mv "$STUB/load.new" "$STUB/load" ;;
      clear) grep -xF "$STUB_UDID" "$STUB/booted" >"$STUB/booted.new"; mv "$STUB/booted.new" "$STUB/booted" ;;
    esac
  fi
  exec /bin/sleep "${STUB_WAIT_SLEEP:-0.02}"
fi
[ "$*" = 30 ] || exec /bin/sleep "$@"
echo "sleep 30" >>"$STUB/calls.log"
[ ! -f "$STUB/warm-also" ] || { cat "$STUB/warm-also" >>"$STUB/booted"; rm "$STUB/warm-also"; }
if [ -s "$STUB/seq" ]; then
  head -n 1 "$STUB/seq" >"$STUB/load.new"
  mv "$STUB/load.new" "$STUB/load"
  tail -n +2 "$STUB/seq" >"$STUB/seq.new"
  mv "$STUB/seq.new" "$STUB/seq"
fi
exec /bin/sleep "${STUB_STEP_SLEEP:-0.02}"
SH
cat >"$base/bin/ps" <<'SH'
#!/usr/bin/env bash
[ "$*" = "-Ao pid=,pcpu=,comm=" ] || exit 1
echo " 4242  85.3 /Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/XPCServices/com.apple.CoreSimulator.CoreSimulatorService.xpc/Contents/MacOS/com.apple.CoreSimulator.CoreSimulatorService"
echo " 4343  12.0 /Library/Developer/CoreSimulator/Volumes/iOS_23A/Profiles/Runtimes/iOS 27.2.simruntime/Contents/Resources/RuntimeRoot/usr/libexec/backboardd"
echo " 5555   3.0 /usr/bin/unrelated"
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
  : >"$STUB/seq"
  : >"$STUB/wseq"
}
# The script runs with default signal dispositions (a background job would otherwise ignore INT).
warmup_env=(TRACKEX_UI_WARMUP_MIN=0)
launch() {
  exec env -u TRACKEX_UI_WARMUP_MIN -u TRACKEX_UI_SHOTS -u TRACKEX_UI_EXCLUSIVE PATH="$base/bin:$PATH" STUB="$STUB" STUB_UDID="$UDID" \
    CLEAN_DEV_BUILDS="$STUB/builds" TRACKEX_HUB_BIN="$base/bin/hub" ${warmup_env[@]+"${warmup_env[@]}"} "$@" \
    perl -e '$SIG{$_} = "DEFAULT" for qw(INT TERM HUP); exec @ARGV' bash "$SCRIPT"
}
run() { out="$(launch "$@" 2>&1)"; status=$?; }
line_of() { grep -nF -- "$1" "$STUB/calls.log" | head -n 1 | cut -d: -f1; }
has() { grep -qF -- "$1" "$STUB/calls.log"; }
said() { [[ "$out" == *"$1"* ]]; }
sleeps() { grep -cxF "sleep 30" "$STUB/calls.log"; }
waits() { grep -cxF "sleep 60" "$STUB/calls.log"; }
boots() { grep -c "simctl boot $UDID" "$STUB/calls.log"; }
last_line_of() { grep -nF -- "$1" "$STUB/calls.log" | tail -n 1 | cut -d: -f1; }
kept() { printf '%s\n' "$out" | sed -n 's/^ui-test: failed; scratch kept at //p'; }
xcb_dead() { ! kill -0 "$(cat "$STUB/xcodebuild.pid")" 2>/dev/null; }
shut_down() { has "simctl shutdown $UDID" && ! grep -qxF "$UDID" "$STUB/booted"; }

# DEC-063: by default other projects' simulators are ignored: no wait, one boot.
setup 1.00 1 "$OTHER"
run
expect "without TRACKEX_UI_EXCLUSIVE another booted simulator neither waits nor stops the boot" \
  '[ "$status" -ne 75 ] && [ "$(waits)" -eq 0 ] && [ "$(boots)" -eq 1 ] && ! said "ui-test: waiting for the simulator (another simulator"'
setup 1.00 1
echo "$OTHER" >"$STUB/boot-also"
run
expect "without TRACKEX_UI_EXCLUSIVE a simulator coming up after the boot is ignored" \
  '! said "ui-test: another simulator came up" && [ "$(boots)" -eq 1 ] && ! has "simctl shutdown $OTHER"'

# Simulator gate (DEC-023, with TRACKEX_UI_EXCLUSIVE=1 since DEC-063): no refusal at start; the wait happens
# after the build, right before the boot.
setup 1.00 1 "$OTHER"
printf -- '-\nclear\n' >"$STUB/wseq"
run TRACKEX_UI_EXCLUSIVE=1
w1="$(line_of "sleep 60")"
expect "another booted simulator does not refuse the start; the build runs first" \
  '[ "$status" -ne 75 ] && [ -n "$w1" ] && [ "$(line_of build-for-testing)" -lt "$w1" ]'
expect "it waits every 60 s while another simulator is booted, then boots once" \
  '[ "$(waits)" -eq 2 ] && [ "$(printf "%s\n" "$out" | grep -cxF "ui-test: waiting for the simulator (another simulator is booted ($OTHER))")" -eq 2 ] && [ "$(boots)" -eq 1 ] && [ "$(line_of "simctl boot $UDID")" -gt "$(last_line_of "sleep 60")" ]'
expect "after the wait the run goes on and shuts its device down" \
  '[ "$status" -eq 1 ] && said "hub exited at start" && said "ui-test: settled at" && shut_down'
k="$(kept)"
expect "samples taken while waiting go to load.txt with phase wait" \
  '[ -n "$k" ] && awk "\$2 == \"wait\"" "$k/load.txt" | grep -q .'

setup 13.50 1
printf 'load:11.00\n' >"$STUB/wseq"
run
expect "a 1-minute load above 12 waits instead of refusing, then boots" \
  '[ "$status" -ne 75 ] && has xcodebuild && [ "$(waits)" -eq 1 ] && said "ui-test: waiting for the simulator (1-minute load 13.50 is above TRACKEX_UI_START_LOAD 12)" && [ "$(boots)" -eq 1 ]'
setup 5.00 1
printf 'load:3.00\n' >"$STUB/wseq"
run TRACKEX_UI_START_LOAD=4
expect "TRACKEX_UI_START_LOAD lowers the gate limit" \
  '[ "$(waits)" -eq 1 ] && said "load 5.00 is above TRACKEX_UI_START_LOAD 4" && [ "$(boots)" -eq 1 ]'
setup 1.00 1 "$UDID"
run
expect "the script's own booted device does not block the gate, and is reused without a second boot" \
  '[ "$status" -ne 75 ] && [ "$(waits)" -eq 0 ] && has "build-for-testing" && ! has "simctl boot " && has "simctl bootstatus $UDID -b" && shut_down'

# Gate timeout: the other simulator never goes away.
setup 1.00 1 "$OTHER"
run TRACKEX_UI_EXCLUSIVE=1 TRACKEX_UI_GATE_TIMEOUT=120
expect "the gate times out with exit 75 after TRACKEX_UI_GATE_TIMEOUT without booting" \
  '[ "$status" -eq 75 ] && [ "$(waits)" -eq 2 ] && said "another simulator is booted ($OTHER) after 120 s (TRACKEX_UI_GATE_TIMEOUT 120)" && has build-for-testing && ! has "simctl boot " && ! has "simctl bootstatus" && has "simctl shutdown $UDID"'
setup 1.00 1 "$OTHER"
run TRACKEX_UI_EXCLUSIVE=1
expect "the default gate timeout is 3600 s of 60 s checks" \
  '[ "$status" -eq 75 ] && [ "$(waits)" -eq 60 ] && said "after 3600 s (TRACKEX_UI_GATE_TIMEOUT 3600)" && ! has "simctl boot "'
setup 1.00 1
run TRACKEX_UI_GATE_TIMEOUT=1h
expect "a malformed TRACKEX_UI_GATE_TIMEOUT exits 2" '[ "$status" -eq 2 ] && said "TRACKEX_UI_GATE_TIMEOUT must be whole seconds" && ! has xcodebuild'

# Recheck after the boot: another simulator comes up during this run's boot.
setup 1.00 1
echo "$OTHER" >"$STUB/boot-also"
printf 'clear\n' >"$STUB/wseq"
run TRACKEX_UI_EXCLUSIVE=1
first_boot="$(line_of "simctl boot $UDID")"; shut="$(line_of "simctl shutdown $UDID")"
expect "another simulator after the boot: shut down, wait, boot again" \
  'said "ui-test: another simulator came up; shutting down and waiting" && [ -n "$shut" ] && [ "$shut" -gt "$first_boot" ] && [ "$(line_of "sleep 60")" -gt "$shut" ] && [ "$(boots)" -eq 2 ] && [ "$(last_line_of "simctl boot $UDID")" -gt "$(line_of "sleep 60")" ]'
expect "bootstatus waits only for the boot that stayed alone" \
  '[ "$(line_of "simctl bootstatus $UDID -b")" -gt "$(last_line_of "simctl boot $UDID")" ] && [ "$status" -eq 1 ] && said "hub exited at start" && shut_down'
setup 1.00 1
echo "$OTHER" >"$STUB/boot-also"
run TRACKEX_UI_EXCLUSIVE=1 TRACKEX_UI_GATE_TIMEOUT=60
expect "the wait after a recheck counts against the same gate timeout" \
  '[ "$status" -eq 75 ] && [ "$(waits)" -eq 1 ] && [ "$(boots)" -eq 1 ] && said "after 60 s (TRACKEX_UI_GATE_TIMEOUT 60)" && ! has "simctl bootstatus" && shut_down'

# Waiting does not count against TRACKEX_UI_TIMEOUT: 4 s of waiting with a 3 s overall timeout.
setup 1.00 1 "$OTHER"
printf -- '-\nclear\n' >"$STUB/wseq"
run TRACKEX_UI_EXCLUSIVE=1 TRACKEX_UI_TIMEOUT=3 STUB_WAIT_SLEEP=2
expect "time spent waiting for the simulator is outside the overall timeout" \
  '[ "$(waits)" -eq 2 ] && [ "$status" -eq 1 ] && said "hub exited at start" && ! said "overall timeout"'
setup 1.00 1 "$OTHER"
printf -- '-\nclear\n' >"$STUB/wseq"
started=$SECONDS
run TRACKEX_UI_EXCLUSIVE=1 TRACKEX_UI_TIMEOUT=3 STUB_WAIT_SLEEP=2 STUB_BOOTSTATUS=hang
expect "the watchdog runs again after the gate and still bounds the run" \
  '[ "$status" -eq 124 ] && said "overall timeout of 3 s" && [ $((SECONDS - started)) -ge 4 ] && [ $((SECONDS - started)) -lt 30 ] && shut_down'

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
expect "it gets the newest iOS runtime, by number" \
  'has "simctl create trackex-ui-test iPhone 17 com.apple.CoreSimulator.SimRuntime.iOS-27-10"'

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

# Warm-up: a boot spike of 40 falls to 20, then 11; nothing touches the device before it settles.
setup 1.00 1
printf '20.00\n11.00\n' >"$STUB/seq"
run STUB_LOAD_BOOT=40.00
st="$(line_of "simctl bootstatus $UDID -b")"; last_sleep="$(last_line_of "sleep 30")"
expect "the settle step checks after bootstatus until the load is at most 12, every 30 s" \
  '[ "$(sleeps)" -eq 2 ] && [ "$(line_of "sleep 30")" -gt "$st" ]'
expect "uninstall, Keychain reset and the hub start only after settle" \
  '[ "$(line_of "simctl uninstall $UDID")" -gt "$last_sleep" ] && [ "$(line_of "simctl keychain $UDID reset")" -gt "$last_sleep" ] && [ "$(line_of "hub ")" -gt "$last_sleep" ]'
expect "prints the boot peak and the settle time in UTC" \
  'said "ui-test: boot peak 40.00" && [[ "$out" =~ ui-test:\ settled\ at\ [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\ after\ [0-9]+\ s ]]'
expect "the boot spike of 40 is not capped; the peak load counts from settle" \
  '[ "$status" -eq 1 ] && said "ui-test: peak load 11.00" && ! said "exceeds" && said "hub exited at start"'
k="$(kept)"
expect "load.txt tags each sample with its phase" \
  '[ -n "$k" ] && awk "\$2 == \"boot\" && \$3 == \"40.00\"" "$k/load.txt" | grep -q . && awk "\$2 == \"run\"" "$k/load.txt" | grep -q .'
expect "the process sampler keeps time, pid, %cpu and name of simulator processes only, printed as a path" \
  'said "ui-test: process samples at $k/procs.txt" && grep -qE "^[0-9]{2}:[0-9]{2}:[0-9]{2} 4242 85.3 .*CoreSimulatorService$" "$k/procs.txt" && grep -qE "^[0-9]{2}:[0-9]{2}:[0-9]{2} 4343 12.0 .*iOS 27.2.simruntime/.*backboardd$" "$k/procs.txt" && ! grep -q 5555 "$k/procs.txt"'

# Settle timeout: the load stays at 40.
setup 1.00 1
run STUB_LOAD_BOOT=40.00 TRACKEX_UI_SETTLE_TIMEOUT=30
expect "a load that never settles exits 75 after TRACKEX_UI_SETTLE_TIMEOUT and shuts the device down" \
  '[ "$status" -eq 75 ] && said "load 40.00 still above TRACKEX_UI_SETTLE_LOAD 12 after 30 s" && [ "$(sleeps)" -eq 1 ] && shut_down'
expect "nothing is uninstalled, reset or started after a settle timeout" \
  '! has "simctl uninstall" && ! has "simctl keychain" && ! has "hub " && ! has test-without-building'
expect "a settle timeout prints the boot peak and no capped peak" \
  'said "ui-test: boot peak 40.00" && said "ui-test: peak load none" && ! said "exceeds"'
setup 1.00 1
run STUB_LOAD_BOOT=40.00
expect "the default settle timeout is 600 s of 30 s checks" \
  '[ "$status" -eq 75 ] && [ "$(sleeps)" -eq 20 ] && said "after 600 s (TRACKEX_UI_SETTLE_TIMEOUT 600)"'
setup 1.00 1
run STUB_LOAD_BOOT=13.00 TRACKEX_UI_SETTLE_LOAD=14 TRACKEX_UI_MAX_LOAD=40
expect "TRACKEX_UI_SETTLE_LOAD raises the settle limit" \
  '[ "$(sleeps)" -eq 0 ] && said "ui-test: settled at" && [ "$status" -eq 1 ]'
setup 1.00 1
run TRACKEX_UI_SETTLE_TIMEOUT=ten
expect "a malformed TRACKEX_UI_SETTLE_TIMEOUT exits 2" '[ "$status" -eq 2 ] && ! has xcodebuild'

# Fixed warm-up (DEC-025): a low load right after bootstatus (the lagging reading) does not settle the run.
warmup_env=()
setup 1.00 1
run
st="$(line_of "simctl bootstatus $UDID -b")"; last_sleep="$(last_line_of "sleep 30")"
expect "by default it waits 300 s in 30 s steps after bootstatus even when the load is low" \
  '[ "$(sleeps)" -eq 10 ] && [ "$(line_of "sleep 30")" -gt "$st" ] && [ "$(boots)" -eq 1 ]'
expect "nothing touches the device before the fixed wait ends" \
  '[ "$(line_of "simctl uninstall $UDID")" -gt "$last_sleep" ] && [ "$(line_of "simctl keychain $UDID reset")" -gt "$last_sleep" ] && [ "$(line_of "hub ")" -gt "$last_sleep" ] && said "ui-test: settled at" && [ "$status" -eq 1 ]'
warmup_env=(TRACKEX_UI_WARMUP_MIN=0)
setup 1.00 1
run TRACKEX_UI_WARMUP_MIN=5m
expect "a malformed TRACKEX_UI_WARMUP_MIN exits 2" \
  '[ "$status" -eq 2 ] && said "TRACKEX_UI_WARMUP_MIN must be whole seconds" && ! has xcodebuild'
setup 1.00 1
run TRACKEX_UI_WARMUP_MIN=-1
expect "a negative TRACKEX_UI_WARMUP_MIN exits 2" '[ "$status" -eq 2 ] && ! has xcodebuild'
# The load is 40 throughout: the fixed 60 s is not checked against it; the settle timeout of 30 s counts
# from the end of the fixed wait.
setup 1.00 1
run STUB_LOAD_BOOT=40.00 TRACKEX_UI_WARMUP_MIN=60 TRACKEX_UI_SETTLE_TIMEOUT=30
expect "the settle timeout counts from the end of the fixed wait" \
  '[ "$status" -eq 75 ] && [ "$(sleeps)" -eq 3 ] && said "load 40.00 still above TRACKEX_UI_SETTLE_LOAD 12 after 30 s" && shut_down && ! has "simctl uninstall"'
# A spike of 50 during the fixed wait (held long enough for the 5 s sampler) falls to 11 before it ends.
setup 1.00 1
printf '50.00\n11.00\n' >"$STUB/seq"
run STUB_LOAD_BOOT=5.00 TRACKEX_UI_WARMUP_MIN=60 STUB_STEP_SLEEP=6
k="$(kept)"
expect "the boot peak covers the fixed wait; the run settles right after it" \
  '[ "$(sleeps)" -eq 2 ] && said "ui-test: boot peak 50.00" && said "ui-test: peak load 11.00" && [ -n "$k" ] && awk "\$2 == \"boot\" && \$3 == \"50.00\"" "$k/load.txt" | grep -q .'
expect "the settle time counts from bootstatus" \
  '[[ "$out" =~ ui-test:\ settled\ at\ [0-9TZ:-]+\ after\ ([0-9]+)\ s ]] && [ "${BASH_REMATCH[1]}" -ge 12 ] && [ "${BASH_REMATCH[1]}" -lt 30 ]'
# Another simulator comes up during the fixed wait: shut down, wait at the gate, boot and warm up again.
setup 1.00 1
echo "$OTHER" >"$STUB/warm-also"
printf 'clear\n' >"$STUB/wseq"
run TRACKEX_UI_EXCLUSIVE=1 TRACKEX_UI_WARMUP_MIN=60
shut="$(line_of "simctl shutdown $UDID")"
expect "another simulator during the fixed wait: shut down and wait" \
  'said "ui-test: another simulator came up; shutting down and waiting" && [ -n "$shut" ] && [ "$shut" -gt "$(line_of "sleep 30")" ] && [ "$(line_of "sleep 60")" -gt "$shut" ]'
expect "then it boots again and runs the whole fixed wait afresh before anything touches the device" \
  '[ "$(boots)" -eq 2 ] && [ "$(grep -c "simctl bootstatus $UDID -b" "$STUB/calls.log")" -eq 2 ] && [ "$(sleeps)" -eq 3 ] && [ "$(line_of "simctl uninstall $UDID")" -gt "$(last_line_of "sleep 30")" ] && [ "$status" -eq 1 ] && said "hub exited at start" && shut_down'

# Peak-load cap from settle to the end: the load rises to 31 once the hub starts.
setup 1.00 1
run STUB_LOAD_HUB=31.00
expect "a peak above 30 after settle is reported as a failure" \
  'said "ui-test: peak load 31.00" && said "FAIL: peak load 31.00 exceeds TRACKEX_UI_MAX_LOAD 30" && [ "$status" -ne 0 ]'
setup 1.00 1
run STUB_LOAD_HUB=31.00 TRACKEX_UI_MAX_LOAD=40
expect "TRACKEX_UI_MAX_LOAD raises the cap" 'said "ui-test: peak load 31.00" && ! said "exceeds"'
setup 1.00 1
run
expect "a calm run settles at once and reports no peak failure" '[ "$(sleeps)" -eq 0 ] && ! said "exceeds"'

# Design screenshots (DEC-027): TRACKEX_UI_SHOTS adds a result bundle to the test call and exports its
# attachments after the tests; without it nothing changes.
expect "-resultBundlePath appears once, only in the TRACKEX_UI_SHOTS branch" \
  '[ "$(count "-resultBundlePath")" -eq 1 ] && grep -qxF "[ -z \"\$SHOTS\" ] || shots_args=(-resultBundlePath \"\$work/run.xcresult\")" "$SCRIPT"'
expect "the test call passes the shots arguments and the build call does not" \
  "awk '/test-without-building/,/\\|\\| status=/' \"\$SCRIPT\" | grep -qF 'shots_args[@]' && ! awk '/build-for-testing \\\\/,/-quiet/' \"\$SCRIPT\" | grep -qF 'shots_args'"
expect "the export runs after the tests, only with TRACKEX_UI_SHOTS, via xcresulttool export attachments" \
  '[ "$(grep -n "^run_ui_tests \"\$test_log\"" "$SCRIPT" | cut -d: -f1)" -lt "$(grep -n "  export_shots \"\$work/run.xcresult\" \"\$SHOTS\"" "$SCRIPT" | cut -d: -f1)" ] && grep -B1 "  export_shots \"\$work/run.xcresult\"" "$SCRIPT" | grep -qxF "if [ -n \"\$SHOTS\" ]; then" && grep -qF "xcrun xcresulttool export attachments --path \"\$1\" --output-path" "$SCRIPT"'
expect "a failed export fails the run after the test result" \
  '[ "$(grep -nxF "require_tests \"\$test_log\"" "$SCRIPT" | cut -d: -f1)" -lt "$(grep -n "could not export the screenshots" "$SCRIPT" | cut -d: -f1)" ]'
setup 1.00 1
touch "$STUB/not-a-dir"
run TRACKEX_UI_SHOTS="$STUB/not-a-dir"
expect "a TRACKEX_UI_SHOTS that is not a directory exits 2 before the build" \
  '[ "$status" -eq 2 ] && said "TRACKEX_UI_SHOTS must name a directory" && ! has xcodebuild'
setup 1.00 1
run TRACKEX_UI_SHOTS="$STUB/shots/new"
expect "TRACKEX_UI_SHOTS creates the directory and the run goes on" \
  '[ -d "$STUB/shots/new" ] && [ "$status" -eq 1 ] && said "hub exited at start" && has build-for-testing && ! has resultBundlePath'
setup 1.00 1
run
expect "without TRACKEX_UI_SHOTS no xcodebuild call names a result bundle and nothing is exported" \
  'has build-for-testing && ! has resultBundlePath && ! has xcresulttool'

# After the reset: the container is checked before the app starts again, Location is allowed only then (the suite
# itself runs without it), and the second test call pairs with an invitation of its own.
at() { grep -n -- "$1" "$SCRIPT" | head -n 1 | cut -d: -f1; }
expect "the reset check runs after the suite and before the app starts again" \
  '[ "$(at "^run_ui_tests \"\$test_log\"")" -lt "$(at "tools/e2e/reset_check.py\" \"\$container\"")" ] && [ "$(at "tools/e2e/reset_check.py\" \"\$container\"")" -lt "$(at "run_ui_tests \"\$after_log\"")" ]'
expect "Location is allowed and the route started once, after the reset check" \
  '[ "$(count "grant location-always")" -eq 1 ] && [ "$(at "tools/e2e/reset_check.py\" \"\$container\"")" -lt "$(at "grant location-always")" ] && [ "$(at "simctl location \"\$udid\" start")" -lt "$(at "run_ui_tests \"\$after_log\"")" ]'
expect "the second call gets a second invitation" \
  '[ "$(count " invite)\"")" -eq 3 ] && grep -qF "TEST_RUNNER_TRACKEX_INVITE_AFTER_RESET=\"\$after_invite\"" "$SCRIPT"'
expect "the test it starts exists and reads that invitation" \
  'grep -qF "func $(sed -n "s/^after_reset=.*TrackexAppUITests\/\(test[A-Za-z]*\))$/\1/p" "$SCRIPT")()" "$ROOT/AppUITests/AfterResetUITests.swift" && grep -qF "TRACKEX_INVITE_AFTER_RESET" "$ROOT/AppUITests/AfterResetUITests.swift"'
# The hub check after the reset on its own, against days held in memory. DAYS is {date: [[time, lat, source], ...]}.
awk '/<<.PY. \|\| fail "the app.s own recording/ { on = 1; next } on && /^PY$/ { exit } on' "$SCRIPT" >"$base/recorded.py"
recorded() {
  out="$(TOKEN=t HUB_URL=https://hub.invalid DAYS="$1" python3 -I -B - "$base/recorded.py" 2>&1 <<'PY'
import io, json, os, sys, time, urllib.request
days = json.loads(os.environ["DAYS"])
def urlopen(request, **_):
    last = request.full_url.split("/v1/days", 1)[1]
    if last.startswith("?"):
        reply = {"days": [{"date": date} for date in days]}
    else:
        reply = {"points": [{"timestamp": t, "lat": lat, "lon": -0.1, "source": source} for t, lat, source in days[last[1:]]]}
    return io.BytesIO(json.dumps(reply).encode())
urllib.request.urlopen = urlopen
time.sleep = lambda _: None
exec(compile(open(sys.argv[1]).read(), "recorded", "exec"))
PY
)"
  status=$?
}
p1='["2026-06-01T23:59:55Z",51.5,"phone"]' p2='["2026-06-02T00:00:05Z",51.5,"phone"]'
recorded "{\"2026-06-01\":[$p1,$p2]}"
expect "two points of the drive on one day pass" '[ "$status" -eq 0 ] && said "hub holds 2 points"'
recorded "{\"2026-06-01\":[$p1],\"2026-06-02\":[$p2]}"
expect "a drive over midnight passes" '[ "$status" -eq 0 ] && said "hub holds 2 points"'
recorded "{\"2026-06-01\":[$p1],\"2026-06-02\":[$p1]}"
expect "one point returned twice fails" '[ "$status" -ne 0 ] && said "no points of the route"'
recorded "{\"2026-06-01\":[$p1],\"2026-06-02\":[[\"2026-06-02T00:00:05Z\",10.0,\"phone\"]]}"
expect "a second point off the route fails" '[ "$status" -ne 0 ] && said "no points of the route"'
recorded "{\"2026-06-01\":[$p1],\"2026-06-02\":[[\"2026-06-02T00:00:05Z\",51.5,\"overland\"]]}"
expect "a second point that is not the phone's fails" '[ "$status" -ne 0 ] && said "no points of the route"'

if out="$(python3 -I -B "$ROOT/tools/e2e/tests/test_reset_check.py" 2>&1)"; then
  pass "the reset check tells a clean container from one with something left"
else
  printf '%s\n' "$out" >&2
  fail "test_reset_check.py"
fi
if out="$(python3 -I -B "$ROOT/tools/e2e/tests/test_newest_runtime.py" 2>&1)"; then
  pass "the newest simulator runtime is chosen by its numbers"
else
  printf '%s\n' "$out" >&2
  fail "test_newest_runtime.py"
fi

# export_shots on its own, against an xcrun stand-in that exports a fixture manifest and files.
awk '/^export_shots\(\) \{$/,/^}$/' "$SCRIPT" >"$base/export_shots.sh"
mkdir -p "$base/xbin"
cat >"$base/xbin/xcrun" <<'SH'
#!/usr/bin/env bash
echo "xcrun $*" >>"$XSTUB/calls.log"
[ "$1 $2 $3" = "xcresulttool export attachments" ] || exit 1
[ "${XSTUB_MODE:-ok}" != fail ] || { echo "error: the result bundle is unreadable" >&2; exit 1; }
out=""
while [ "$#" -gt 0 ]; do [ "$1" != --output-path ] || out="$2"; shift; done
cp "$XSTUB/fixture/"* "$out/"
SH
chmod +x "$base/xbin/xcrun"
U1=0A1B2C3D-4E5F-6071-8293-A4B5C6D7E8F9
U2=1A1B2C3D-4E5F-6071-8293-A4B5C6D7E8F9
# xsetup <manifest>: a fresh export fixture in $XSTUB.
xsetup() {
  n=$((n + 1))
  XSTUB="$base/x$n"
  mkdir -p "$XSTUB/fixture" "$XSTUB/work" "$XSTUB/out"
  printf 'map' >"$XSTUB/fixture/a.png"
  printf 'day' >"$XSTUB/fixture/b.png"
  printf 'log' >"$XSTUB/fixture/c.txt"
  printf 'odd' >"$XSTUB/fixture/d.png"
  printf '%s' "$1" >"$XSTUB/fixture/manifest.json"
  : >"$XSTUB/calls.log"
}
xrun() {
  out="$(XSTUB="$XSTUB" PATH="$base/xbin:$PATH" bash -c 'set -euo pipefail; work="$XSTUB/work"; . "$1"; export_shots "$XSTUB/run.xcresult" "$XSTUB/out"' _ "$base/export_shots.sh" 2>&1)"
  status=$?
}
xsetup '[{"testIdentifier":"TrackexAppUITests/testMapPeriodsSpeedDayAndDeletion()","attachments":[
  {"exportedFileName":"a.png","suggestedHumanReadableName":"design-map_0_'"$U1"'.png","isAssociatedWithFailure":false},
  {"exportedFileName":"b.png","suggestedHumanReadableName":"design-day_1_'"$U2"'.png","isAssociatedWithFailure":false},
  {"exportedFileName":"c.txt","suggestedHumanReadableName":"log_2_'"$U1"'.txt","isAssociatedWithFailure":false}]},
  {"testIdentifier":"TrackexAppUITests/testStopBannerForEachLocationSetting()","attachments":[
  {"exportedFileName":"d.png","suggestedHumanReadableName":"odd name.png","isAssociatedWithFailure":false}]}]'
xrun
expect "export_shots asks xcresulttool for the run's attachments" \
  'grep -qxF "xcrun xcresulttool export attachments --path $XSTUB/run.xcresult --output-path $XSTUB/work/attachments" "$XSTUB/calls.log"'
expect "each PNG is named after its attachment" \
  '[ "$status" -eq 0 ] && [ "$(cat "$XSTUB/out/design-map.png")" = map ] && [ "$(cat "$XSTUB/out/design-day.png")" = day ] && said "ui-test: shot design-map.png" && said "ui-test: shot design-day.png"'
expect "a name without Xcode's index and UUID is kept, made safe for a file name" \
  '[ "$(cat "$XSTUB/out/odd_name.png")" = odd ]'
expect "a text attachment is copied as .txt and nothing else is" \
  '[ "$(cat "$XSTUB/out/log.txt")" = log ] && [ "$(ls "$XSTUB/out" | wc -l | tr -d " ")" -eq 4 ]'
xsetup '[]'
XSTUB_MODE=fail xrun
expect "a failed xcresulttool export fails export_shots and copies nothing" \
  '[ "$status" -ne 0 ] && said "the result bundle is unreadable" && [ -z "$(ls "$XSTUB/out")" ]'
xsetup '[{"testIdentifier":"t","attachments":[{"exportedFileName":"c.txt","suggestedHumanReadableName":"log.txt","isAssociatedWithFailure":false}]}]'
xrun
expect "a run without a PNG attachment fails export_shots, with its text attachment copied" \
  '[ "$status" -ne 0 ] && said "the run holds no PNG attachment" && [ "$(ls "$XSTUB/out")" = log.txt ]'

if [ "$failures" -ne 0 ]; then echo "$failures check(s) failed" >&2; exit 1; fi
echo "all ui-test static checks passed"
