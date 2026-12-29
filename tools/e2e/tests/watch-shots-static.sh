#!/usr/bin/env bash
# Checks tools/e2e/watch-shots.sh without booting a simulator (DEC-021, DEC-027): static checks of the build
# destination, defaults and traps, then runs of the script against stand-ins for xcrun, xcodebuild, xcodegen,
# sysctl and sleep that record every call. Covers the arguments, the build under $CLEAN_DEV_BUILDS/trackex
# before the boot, the shared-simulator gate (60 s checks, gate timeout with exit 75 and no boot, the recheck
# after the boot and during the warm-up), the fixed 300 s warm-up, the settle wait with exit 75, both
# screenshots and the complication note, the whole-run timeout, INT, TERM and HUP, and the shutdown on
# every path.
# The `sleep` stand-in shortens 60 s gate checks and 30 s warm-up steps to $STUB_SLEEP (default 0.02 s) and
# logs them; a 60 s check applies the next action from $STUB/wseq (`load:N` or `clear`), a 30 s step the next
# load from $STUB/seq and brings up the simulators in $STUB/warm-also (once). Other sleeps are shortened too.
# Runs set TRACKEX_WATCH_WARMUP_MIN=0 unless they say otherwise; `warmup_env=()` runs with the default.
# shellcheck disable=SC2034  # variables set here are read inside the eval'd expect strings
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
SCRIPT="$ROOT/tools/e2e/watch-shots.sh"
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
bash -n "$SCRIPT" && pass "watch-shots.sh parses" || fail "watch-shots.sh does not parse"
src="$(cat "$SCRIPT")"
for sig in EXIT INT TERM HUP; do
  expect "trap covers $sig" "grep -qE '^trap .* $sig\$' \"\$SCRIPT\""
done
expect "builds scheme TrackexWatch for the watchOS simulator, unsigned, under \$CLEAN_DEV_BUILDS/trackex" \
  'grep -qF -- "-scheme TrackexWatch -destination '"'"'generic/platform=watchOS Simulator'"'"'" "$SCRIPT" && grep -qF -- "-derivedDataPath \"\$BUILD/xcode\"" "$SCRIPT" && grep -qxF "BUILD=\"\$CLEAN_DEV_BUILDS/trackex\"" "$SCRIPT" && grep -qF "CODE_SIGNING_ALLOWED=NO" "$SCRIPT"'
expect "defaults: start and settle load 12, gate 3600 s, warm-up 300 s, settle 600 s, whole run 7200 s" \
  '[[ "$src" == *"TRACKEX_WATCH_START_LOAD:-12}"* && "$src" == *"TRACKEX_WATCH_SETTLE_LOAD:-12}"* && "$src" == *"TRACKEX_WATCH_GATE_TIMEOUT:-3600}"* && "$src" == *"TRACKEX_WATCH_WARMUP_MIN:-300}"* && "$src" == *"TRACKEX_WATCH_SETTLE_TIMEOUT:-600}"* && "$src" == *"TRACKEX_WATCH_TIMEOUT:-7200}"* ]]'
expect "the gate checks every 60 s and the warm-up steps at most 30 s" \
  "awk '/^wait_for_simulator\\(\\)/,/^}\$/' \"\$SCRIPT\" | grep -qxF '    pause 60' && awk '/^fixed_warm_up\\(\\)/,/^}\$/' \"\$SCRIPT\" | grep -qxF '    step=30'"
expect "the fixed warm-up reads no load" "! awk '/^fixed_warm_up\\(\\)/,/^}\$/' \"\$SCRIPT\" | grep -qE 'load1|SETTLE_LOAD'"
expect "the device is never erased" '! grep -qF "simctl erase" "$SCRIPT"'
expect "the three screens use simctl io screenshot" \
  '[ "$(grep -c "simctl io \"\$udid\" screenshot \"\$OUT/design-" "$SCRIPT")" -eq 3 ]'

# Stand-ins. Each run gets its own directory: calls.log records every call in order.
UDID=11111111-2222-3333-4444-555555555555
OTHER=99999999-8888-7777-6666-555555555555
base="$(mktemp -d "$CLEAN_DEV_BUILDS/trackex/e2e/watch-static.XXXXXX")"
trap 'rm -rf "$base"' EXIT
mkdir -p "$base/bin"
cat >"$base/bin/xcrun" <<'SH'
#!/usr/bin/env bash
echo "xcrun $*" >>"$STUB/calls.log"
[ "$1" = simctl ] || exit 1
case "$2 $3" in
  "list devices")
    echo "== Devices =="
    echo "-- watchOS 27.2 --"
    if [ "$4" = available ]; then
      [ ! -f "$STUB/has-device" ] || echo "    trackex-watch-shots ($STUB_UDID) (Shutdown)"
    else
      while read -r u; do echo "    Apple Watch ($u) (Booted)"; done <"$STUB/booted"
    fi ;;
  "list runtimes")
    # The watchOS runtime lists the device types it supports, as simctl does; the script picks from that list.
    echo '{"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-2","supportedDeviceTypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17"}]},{"identifier":"com.apple.CoreSimulator.SimRuntime.watchOS-27-10","supportedDeviceTypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Series-11-46mm"},{"identifier":"com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Ultra-3-49mm"}]},{"identifier":"com.apple.CoreSimulator.SimRuntime.watchOS-27-2","supportedDeviceTypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Ultra-2-49mm"}]}]}' ;;
  "list devicetypes")
    echo '{"devicetypes":[{"name":"iPhone 17","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17"},{"name":"Apple Watch Series 11 (46mm)","identifier":"com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Series-11-46mm"},{"name":"Apple Watch Ultra 3 (49mm)","identifier":"com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Ultra-3-49mm"}]}' ;;
  create*) touch "$STUB/has-device"; echo "$STUB_UDID" ;;
  # The app's data container; the app writes its generated complication images into Documents on launch.
  # STUB_CONTAINER=fail-first: the first lookup fails and later ones succeed.
  "get_app_container "*)
    if [ "${STUB_CONTAINER:-ok}" = fail-first ] && [ ! -f "$STUB/looked" ]; then touch "$STUB/looked"; exit 1; fi
    mkdir -p "$STUB/data/Documents"; echo "$STUB/data" ;;
  launch*)
    case " $* " in
      *" -trackex-render-complications "*)
        mkdir -p "$STUB/data/Documents"
        for family in circular corner rectangular inline; do [ "$family" = "${STUB_OMIT:-}" ] || printf 'png' >"$STUB/data/Documents/design-complication-$family.png"; done ;;
    esac ;;
  bootstatus*) [ "${STUB_BOOTSTATUS:-ok}" != hang ] || exec /bin/sleep 300 ;;
  boot*)
    echo "$3" >>"$STUB/booted"
    [ -z "${STUB_LOAD_BOOT:-}" ] || { echo "$STUB_LOAD_BOOT" >"$STUB/load.new"; mv "$STUB/load.new" "$STUB/load"; }
    [ ! -f "$STUB/boot-also" ] || { cat "$STUB/boot-also" >>"$STUB/booted"; rm "$STUB/boot-also"; } ;;
  shutdown*) grep -vxF "$3" "$STUB/booted" >"$STUB/booted.new"; mv "$STUB/booted.new" "$STUB/booted" ;;
  install*) [ "${STUB_INSTALL:-ok}" = ok ] || exit 1 ;;
  "io $3")
    [ "${STUB_SHOT:-ok}" = ok ] || exit 1
    printf 'png' >"$5" ;;
esac
exit 0
SH
cat >"$base/bin/xcodebuild" <<'SH'
#!/usr/bin/env bash
echo "xcodebuild $*" >>"$STUB/calls.log"
echo $$ >"$STUB/xcodebuild.pid"
case "${STUB_XCB:-ok}" in
  hang) exec /bin/sleep 300 ;;
  fail) exit 65 ;;
esac
while [ "$#" -gt 0 ]; do
  [ "$1" != -derivedDataPath ] || mkdir -p "$2/Build/Products/Debug-watchsimulator/TrackexWatch.app"
  shift
done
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
cat >"$base/bin/sleep" <<'SH'
#!/usr/bin/env bash
echo "sleep $*" >>"$STUB/calls.log"
if [ "$*" = 60 ] && [ -s "$STUB/wseq" ]; then
  action="$(head -n 1 "$STUB/wseq")"
  tail -n +2 "$STUB/wseq" >"$STUB/wseq.new"
  mv "$STUB/wseq.new" "$STUB/wseq"
  case "$action" in
    load:*) echo "${action#load:}" >"$STUB/load.new"; mv "$STUB/load.new" "$STUB/load" ;;
    clear) grep -xF "$STUB_UDID" "$STUB/booted" >"$STUB/booted.new"; mv "$STUB/booted.new" "$STUB/booted" ;;
  esac
fi
if [ "$*" = 30 ]; then
  [ ! -f "$STUB/warm-also" ] || { cat "$STUB/warm-also" >>"$STUB/booted"; rm "$STUB/warm-also"; }
  if [ -s "$STUB/seq" ]; then
    head -n 1 "$STUB/seq" >"$STUB/load.new"
    mv "$STUB/load.new" "$STUB/load"
    tail -n +2 "$STUB/seq" >"$STUB/seq.new"
    mv "$STUB/seq.new" "$STUB/seq"
  fi
fi
exec /bin/sleep "${STUB_SLEEP:-0.02}"
SH
chmod +x "$base/bin/"*

n=0
# setup <load> <device present 0|1> [booted udid...]: a fresh stand-in state in $STUB; shots go to $STUB/out.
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
warmup_env=(TRACKEX_WATCH_WARMUP_MIN=0)
# launch [VAR=value...] [-- args]: the script with default signal dispositions and the output dir $STUB/out.
launch() {
  local envs=() args=("$STUB/out")
  while [ "$#" -gt 0 ]; do
    if [ "$1" = -- ]; then shift; args=("$@"); break; fi
    envs+=("$1")
    shift
  done
  exec env -u TRACKEX_WATCH_WARMUP_MIN -u TRACKEX_WATCH_TIMEOUT PATH="$base/bin:$PATH" STUB="$STUB" \
    STUB_UDID="$UDID" CLEAN_DEV_BUILDS="$STUB/builds" ${warmup_env[@]+"${warmup_env[@]}"} \
    ${envs[@]+"${envs[@]}"} perl -e '$SIG{$_} = "DEFAULT" for qw(INT TERM HUP); exec @ARGV' \
    bash "$SCRIPT" ${args[@]+"${args[@]}"}
}
run() { out="$(launch "$@" 2>&1)"; status=$?; }
line_of() { grep -nF -- "$1" "$STUB/calls.log" | head -n 1 | cut -d: -f1; }
last_line_of() { grep -nF -- "$1" "$STUB/calls.log" | tail -n 1 | cut -d: -f1; }
has() { grep -qF -- "$1" "$STUB/calls.log"; }
said() { [[ "$out" == *"$1"* ]]; }
waits() { grep -cxF "sleep 60" "$STUB/calls.log"; }
steps() { grep -cxF "sleep 30" "$STUB/calls.log"; }
boots() { grep -c "simctl boot $UDID" "$STUB/calls.log"; }
shut_down() { has "simctl shutdown $UDID" && ! grep -qxF "$UDID" "$STUB/booted"; }
xcb_dead() { ! kill -0 "$(cat "$STUB/xcodebuild.pid")" 2>/dev/null; }
kept() { printf '%s\n' "$out" | sed -n 's/^watch-shots: failed; scratch kept at //p'; }

# Arguments.
setup 1.00 1
run --
expect "no argument exits 2 with the usage" '[ "$status" -eq 2 ] && said "usage: tools/e2e/watch-shots.sh <output directory>" && ! has xcodebuild'
setup 1.00 1
run -- "$STUB/a" "$STUB/b"
expect "two arguments exit 2" '[ "$status" -eq 2 ] && said "usage" && ! has xcodebuild'
setup 1.00 1
touch "$STUB/file"
run -- "$STUB/file"
expect "an output path that is a file exits 2" '[ "$status" -eq 2 ] && said "cannot be used" && ! has xcodebuild'
setup 1.00 1
out="$(env -u CLEAN_DEV_BUILDS PATH="$base/bin:$PATH" STUB="$STUB" bash "$SCRIPT" "$STUB/out" 2>&1)"; status=$?
expect "CLEAN_DEV_BUILDS unset exits 2" '[ "$status" -eq 2 ] && said "CLEAN_DEV_BUILDS is not set" && ! has xcodebuild'
setup 1.00 1
run TRACKEX_WATCH_GATE_TIMEOUT=1h
expect "a malformed wait limit exits 2" '[ "$status" -eq 2 ] && said "wait limits must be whole seconds" && ! has xcodebuild'

# A calm run on a prepared device.
setup 1.00 1
run
b="$(line_of "xcodebuild build")"; boot="$(line_of "simctl boot $UDID")"; st="$(line_of "simctl bootstatus $UDID -b")"
expect "a calm run passes" '[ "$status" -eq 0 ] && said "watch-shots: pass"'
expect "the build runs before the boot, under \$CLEAN_DEV_BUILDS/trackex" \
  '[ -n "$b" ] && [ "$b" -lt "$boot" ] && grep "xcodebuild build" "$STUB/calls.log" | grep -qF -- "-derivedDataPath $STUB/builds/trackex/xcode -clonedSourcePackagesDirPath $STUB/builds/trackex/xcode-packages"'
expect "one boot, bootstatus -b after it, no erase" '[ "$(boots)" -eq 1 ] && [ "$st" -gt "$boot" ] && ! has "simctl erase"'
expect "install and launch follow the boot" \
  '[ "$(line_of "simctl install $UDID $STUB/builds/trackex/xcode/Build/Products/Debug-watchsimulator/TrackexWatch.app")" -gt "$st" ] && [ "$(line_of "simctl launch $UDID com.magrathean.trackex.watchkitapp")" -gt "$(line_of "simctl install")" ]'
expect "the watch screen is taken while the app runs, the face after it is closed" \
  '[ "$(line_of "simctl io $UDID screenshot $STUB/out/design-watch.png")" -gt "$(line_of "simctl launch")" ] && [ "$(line_of "simctl terminate $UDID com.magrathean.trackex.watchkitapp")" -gt "$(line_of "design-watch.png")" ] && [ "$(line_of "simctl launch $UDID com.magrathean.trackex.watchkitapp -trackex-skip-permission-prompts -trackex-render-complications")" -gt "$(line_of "simctl terminate")" ]'
expect "the screens and the app's own complication images are written to the output directory" \
  '[ -s "$STUB/out/design-watch.png" ] && [ -s "$STUB/out/design-watch-location-off.png" ] && [ -s "$STUB/out/design-watch-tracking.png" ] && [ -s "$STUB/out/design-complication-circular.png" ] && [ -s "$STUB/out/design-complication-corner.png" ] && [ -s "$STUB/out/design-complication-rectangular.png" ] && [ -s "$STUB/out/design-complication-inline.png" ]'
expect "the device is shut down after a pass and no scratch is left" \
  'shut_down && [ -z "$(ls -A "$STUB/builds/trackex/e2e")" ]'

# A missing device is created with a watchOS runtime and an newest watchOS runtime's own Ultra type (the script prefers one), not booted twice.
setup 1.00 0
run
expect "a missing device is created for watchOS and booted once" \
  'has "simctl create trackex-watch-shots com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Ultra-3-49mm com.apple.CoreSimulator.SimRuntime.watchOS-27-10" && [ "$(boots)" -eq 1 ] && [ "$status" -eq 0 ] && ! has "simctl erase"'
setup 1.00 1 "$UDID"
run
expect "its own booted device does not block the gate and is not booted again" \
  '[ "$(waits)" -eq 0 ] && ! has "simctl boot " && has "simctl bootstatus $UDID -b" && [ "$status" -eq 0 ] && shut_down'

# Complication images an earlier run left on a reused device.
preseed() {
  mkdir -p "$STUB/data/Documents"
  for family in circular corner rectangular inline; do printf 'old' >"$STUB/data/Documents/design-complication-$family.png"; done
}
copied() { find "$STUB/out" -name 'design-complication-*.png' | wc -l | tr -d ' '; }
setup 1.00 1
preseed
run
expect "a complete fresh set replaces the old images, without an erase" \
  '[ "$status" -eq 0 ] && [ "$(copied)" -eq 4 ] && ! grep -rqx old "$STUB/out" && ! has "simctl erase"'
setup 1.00 1
preseed
run STUB_CONTAINER=fail-first STUB_OMIT=corner
expect "a failed lookup after the install fails the run before rendering and copies no old image" \
  '[ "$status" -eq 1 ] && said "could not find the app data folder" && ! has "trackex-render-complications" && [ "$(copied)" -eq 0 ] && ! has "simctl erase" && shut_down'
setup 1.00 1
preseed
run STUB_OMIT=corner
expect "a family the app did not render fails the run, its old image gone" \
  '[ "$status" -eq 1 ] && said "did not render the corner complication" && [ ! -e "$STUB/out/design-complication-corner.png" ] && ! grep -rqx old "$STUB/out" && ! has "simctl erase"'
setup 1.00 1
preseed
chmod 500 "$STUB/data/Documents"
run
chmod 700 "$STUB/data/Documents"
expect "old images that cannot be removed fail the run before rendering" \
  '[ "$status" -eq 1 ] && said "could not remove the old complication images" && ! has "trackex-render-complications" && [ "$(copied)" -eq 0 ]'

# The simulator gate.
setup 1.00 1 "$OTHER"
printf -- '-\nclear\n' >"$STUB/wseq"
run
expect "it waits every 60 s while another simulator is booted, after the build, then boots once" \
  '[ "$(waits)" -eq 2 ] && [ "$(printf "%s\n" "$out" | grep -cxF "watch-shots: waiting for the simulator (another simulator is booted ($OTHER))")" -eq 2 ] && [ "$(line_of "xcodebuild build")" -lt "$(line_of "sleep 60")" ] && [ "$(boots)" -eq 1 ] && [ "$(line_of "simctl boot $UDID")" -gt "$(last_line_of "sleep 60")" ] && [ "$status" -eq 0 ]'
setup 13.50 1
printf 'load:11.00\n' >"$STUB/wseq"
run
expect "a 1-minute load above 12 waits, then boots" \
  '[ "$(waits)" -eq 1 ] && said "1-minute load 13.50 is above TRACKEX_WATCH_START_LOAD 12" && [ "$(boots)" -eq 1 ] && [ "$status" -eq 0 ]'
setup 1.00 1 "$OTHER"
run
expect "the default gate times out after 3600 s of 60 s checks with exit 75, without booting" \
  '[ "$status" -eq 75 ] && [ "$(waits)" -eq 60 ] && said "after 3600 s (TRACKEX_WATCH_GATE_TIMEOUT 3600)" && ! has "simctl boot " && has "simctl shutdown $UDID"'
setup 1.00 1
echo "$OTHER" >"$STUB/boot-also"
printf 'clear\n' >"$STUB/wseq"
run
expect "another simulator after the boot: shut down, wait, boot again" \
  'said "watch-shots: another simulator came up; shutting down and waiting" && [ "$(line_of "simctl shutdown $UDID")" -gt "$(line_of "simctl boot $UDID")" ] && [ "$(line_of "sleep 60")" -gt "$(line_of "simctl shutdown $UDID")" ] && [ "$(boots)" -eq 2 ] && [ "$status" -eq 0 ]'
setup 1.00 1
echo "$OTHER" >"$STUB/warm-also"
printf 'clear\n' >"$STUB/wseq"
run TRACKEX_WATCH_WARMUP_MIN=60
expect "another simulator during the warm-up: shut down, wait, boot and warm up afresh before install" \
  'said "another simulator came up" && [ "$(boots)" -eq 2 ] && [ "$(grep -c "simctl bootstatus $UDID -b" "$STUB/calls.log")" -eq 2 ] && [ "$(steps)" -eq 3 ] && [ "$(line_of "simctl install")" -gt "$(last_line_of "sleep 30")" ] && [ "$status" -eq 0 ]'

# Warm-up and settle.
warmup_env=()
setup 1.00 1
run
expect "by default it waits 300 s in 30 s steps after bootstatus before anything is installed" \
  '[ "$(steps)" -eq 10 ] && [ "$(line_of "sleep 30")" -gt "$(line_of "simctl bootstatus")" ] && [ "$(line_of "simctl install")" -gt "$(last_line_of "sleep 30")" ] && [ "$status" -eq 0 ]'
warmup_env=(TRACKEX_WATCH_WARMUP_MIN=0)
setup 1.00 1
printf '20.00\n11.00\n' >"$STUB/seq"
run STUB_LOAD_BOOT=40.00
expect "after the warm-up it waits until the load is at most 12, every 30 s" \
  '[ "$(steps)" -eq 2 ] && [ "$(line_of "simctl install")" -gt "$(last_line_of "sleep 30")" ] && said "watch-shots: settled at" && [ "$status" -eq 0 ]'
setup 1.00 1
run STUB_LOAD_BOOT=40.00
expect "a load that never settles exits 75 after 600 s, installs nothing and shuts the device down" \
  '[ "$status" -eq 75 ] && [ "$(steps)" -eq 20 ] && said "load 40.00 still above TRACKEX_WATCH_SETTLE_LOAD 12 after 600 s" && ! has "simctl install" && ! has "simctl io" && shut_down'

# Failure paths.
setup 1.00 1
run STUB_XCB=fail
expect "a failed build exits 1 without booting and still shuts down, keeping the scratch" \
  '[ "$status" -eq 1 ] && said "xcodebuild build of TrackexWatch" && ! has "simctl boot " && [ -n "$(kept)" ] && [ -d "$(kept)" ]'
setup 1.00 1
run STUB_INSTALL=fail
expect "a failed install exits 1 and shuts the device down" '[ "$status" -eq 1 ] && said "could not install" && shut_down'
setup 1.00 1
run STUB_SHOT=fail
expect "a failed screenshot exits 1 and shuts the device down" \
  '[ "$status" -eq 1 ] && said "could not take the watch screen" && shut_down && [ ! -e "$STUB/out/design-complication-circular.png" ]'
setup 1.00 1
started=$SECONDS
run STUB_XCB=hang TRACKEX_WATCH_TIMEOUT=2
expect "the whole-run timeout exits 124 and kills xcodebuild" \
  '[ "$status" -eq 124 ] && said "overall timeout of 2 s (TRACKEX_WATCH_TIMEOUT)" && xcb_dead && [ $((SECONDS - started)) -lt 30 ]'
setup 1.00 1
run STUB_BOOTSTATUS=hang TRACKEX_WATCH_TIMEOUT=3
expect "the whole-run timeout during the boot shuts the booted device down" \
  '[ "$status" -eq 124 ] && has "simctl boot $UDID" && shut_down'
setup 1.00 1 "$OTHER"
run TRACKEX_WATCH_TIMEOUT=2 STUB_SLEEP=1
expect "waiting for the simulator counts against the whole-run timeout" \
  '[ "$status" -eq 124 ] && said "overall timeout" && ! has "simctl boot "'

for pair in INT:130 TERM:143 HUP:129; do
  sig="${pair%%:*}" want="${pair##*:}"
  setup 1.00 1
  rm -f "$STUB/xcodebuild.pid"
  launch STUB_BOOTSTATUS=hang >"$STUB/out.txt" 2>&1 &
  pid=$!
  for _ in $(seq 1 100); do has "simctl bootstatus" && break; /bin/sleep 0.1; done
  kill -s "$sig" "$pid"
  for _ in $(seq 1 300); do kill -0 "$pid" 2>/dev/null || break; /bin/sleep 0.1; done
  if kill -0 "$pid" 2>/dev/null; then
    pkill -KILL -P "$pid"
    kill -KILL "$pid"
    fail "$sig: the script was still running 30 s after the signal"
  fi
  wait "$pid"
  status=$?
  out="$(cat "$STUB/out.txt")"
  expect "$sig during the boot exits $want and shuts the device down" \
    '[ "$status" -eq "$want" ] && shut_down && said "watch-shots: failed; scratch kept at"'
done

if [ "$failures" -ne 0 ]; then echo "$failures check(s) failed" >&2; exit 1; fi
echo "all watch-shots static checks passed"
