#!/usr/bin/env bash
# Design screenshots of the Watch app for the DoD review (DEC-027).
#   tools/e2e/watch-shots.sh <output directory>
# Builds the Watch app (scheme TrackexWatch, unsigned) for the watchOS simulator under
# $CLEAN_DEV_BUILDS/trackex, boots one watch simulator, installs and launches the app, and writes
#   design-watch.png                    the watch status screen (`simctl io screenshot`), launched with the
#                                       debug-only -trackex-skip-permission-prompts so no prompt covers it
#   design-watch-location-off.png       a synthetic blocked-location status for the design review
#   design-watch-tracking.png           a synthetic tracking status (the App Store picture)
#   design-complication-<family>.png    the complication views (circular, corner, rectangular, inline), rendered
#                                       by the app itself (-trackex-render-complications) and copied out
# into the output directory (created if missing).
#
# Complication: simctl cannot choose a watch face or place a complication, so the widget extension's views are
# rendered on a dark face stand-in instead; the device is never erased.
#
# Shared simulator (DEC-023, the gate of tools/e2e/ui-test.sh): immediately before `simctl boot` the script
# waits until no simulator other than its own device is booted and the 1-minute load is at most
# TRACKEX_WATCH_START_LOAD (default 12), printing `watch-shots: waiting for the simulator (<reason>)` and
# checking every 60 s, for at most TRACKEX_WATCH_GATE_TIMEOUT (default 3600 s); on timeout it exits 75
# without booting. Right after the boot and every 30 s of the warm-up it checks again; if another simulator
# came up it shuts its own device down and goes back to waiting, within the same gate timeout.
# Warm-up (DEC-025): after `simctl bootstatus -b` a fixed TRACKEX_WATCH_WARMUP_MIN seconds (default 300)
# without a load decision, then until the 1-minute load is at most TRACKEX_WATCH_SETTLE_LOAD (default 12),
# checking every 30 s for at most TRACKEX_WATCH_SETTLE_TIMEOUT (default 600 s); on timeout it exits 75.
# Nothing is installed before it settles.
#
# TRACKEX_WATCH_TIMEOUT (default 7200 s) bounds the whole run, waiting included: on expiry the script stops
# its child, shuts the device down and exits 124. The trap covers EXIT, INT, TERM and HUP and shuts the
# device down on every path. TRACKEX_WATCH_SIM_NAME names the simulator (default trackex-watch-shots); it is
# created (not booted) only when it is missing. The scratch directory (build log) is kept on failure.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
. "$ROOT/scripts/package-resolved-guard.sh"
[ "$#" -eq 1 ] && [ -n "$1" ] || { echo "usage: tools/e2e/watch-shots.sh <output directory>" >&2; exit 2; }
if [ -z "${CLEAN_DEV_BUILDS:-}" ]; then
  echo "error: CLEAN_DEV_BUILDS is not set; build output must go under \$CLEAN_DEV_BUILDS/trackex" >&2
  exit 2
fi
OUT="$(mkdir -p -- "$1" 2>/dev/null && cd -- "$1" && pwd)" \
  || { echo "error: the output directory '$1' cannot be used" >&2; exit 2; }
BUILD="$CLEAN_DEV_BUILDS/trackex"
WATCH_ID="com.magrathean.trackex.watchkitapp"
SIM_NAME="${TRACKEX_WATCH_SIM_NAME:-trackex-watch-shots}"
TIMEOUT="${TRACKEX_WATCH_TIMEOUT:-7200}"
START_LOAD="${TRACKEX_WATCH_START_LOAD:-12}"
SETTLE_LOAD="${TRACKEX_WATCH_SETTLE_LOAD:-12}"
GATE_TIMEOUT="${TRACKEX_WATCH_GATE_TIMEOUT:-3600}"
WARMUP_MIN="${TRACKEX_WATCH_WARMUP_MIN:-300}"
SETTLE_TIMEOUT="${TRACKEX_WATCH_SETTLE_TIMEOUT:-600}"
[[ "$TIMEOUT" =~ ^[1-9][0-9]*$ ]] || { echo "error: TRACKEX_WATCH_TIMEOUT must be whole seconds" >&2; exit 2; }
for v in "$GATE_TIMEOUT" "$WARMUP_MIN" "$SETTLE_TIMEOUT"; do
  [[ "$v" =~ ^[0-9]+$ ]] || { echo "error: wait limits must be whole seconds, got '$v'" >&2; exit 2; }
done
for v in "$START_LOAD" "$SETTLE_LOAD"; do
  [[ "$v" =~ ^[0-9]+(\.[0-9]+)?$ ]] || { echo "error: load limits must be numbers, got '$v'" >&2; exit 2; }
done

fail() { echo "watch-shots: FAIL: $*" >&2; exit 1; }
load1() { sysctl -n vm.loadavg | awk '{print $2}'; }
above() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 > b + 0) }'; }
booted_udids() { xcrun simctl list devices booted | sed -nE 's/.*\(([0-9A-F-]{36})\) \(Booted\).*/\1/p'; }
other_booted() { booted_udids | grep -vxF "${udid:-none}" | tr '\n' ' ' | sed 's/ $//' || true; }

mkdir -p "$BUILD/e2e"
work="$(mktemp -d "$BUILD/e2e/watch.XXXXXX")"
udid=""
shut_udid=""
child_pid=""
watchdog_pid=""
ok=0
cleanup() {
  local status=$?
  set +e
  trap '' INT TERM HUP USR1
  [ -z "$watchdog_pid" ] || kill "$watchdog_pid" 2>/dev/null
  if [ -n "$child_pid" ] && kill -0 "$child_pid" 2>/dev/null; then
    pkill -TERM -P "$child_pid" 2>/dev/null
    kill -TERM "$child_pid" 2>/dev/null
    for _ in $(seq 1 20); do kill -0 "$child_pid" 2>/dev/null || break; /bin/sleep 0.5; done
    kill -0 "$child_pid" 2>/dev/null && { pkill -KILL -P "$child_pid" 2>/dev/null; kill -KILL "$child_pid" 2>/dev/null; }
    wait "$child_pid" 2>/dev/null
  fi
  [ -z "$shut_udid" ] || xcrun simctl shutdown "$shut_udid" >/dev/null 2>&1
  trackex_restore_package_resolved || [ "$status" -ne 0 ] || status=1
  if [ "$status" -eq 0 ] && [ "$ok" = 1 ]; then
    rm -rf "$work"
    echo "watch-shots: pass"
  else
    echo "watch-shots: failed; scratch kept at $work" >&2
    [ "$status" -ne 0 ] || status=1
  fi
  exit "$status"
}
on_signal() { echo "watch-shots: FAIL: $2" >&2; exit "$1"; }
trap cleanup EXIT
trap 'on_signal 130 "interrupted (INT)"' INT
trap 'on_signal 143 "terminated (TERM)"' TERM
trap 'on_signal 129 "hangup (HUP)"' HUP
trap 'on_signal 124 "overall timeout of ${TIMEOUT} s (TRACKEX_WATCH_TIMEOUT) reached"' USR1

# Watchdog for the whole run: after TIMEOUT seconds it signals the script, then stops its children.
perl -e 'sleep $ARGV[0]; kill "USR1", $ARGV[1]; sleep 1; exec "pkill", "-TERM", "-P", $ARGV[1]' "$TIMEOUT" "$$" &
watchdog_pid=$!

# Every wait and long command runs as a tracked background child, so a signal or the watchdog ends it.
# pause <seconds>
pause() { sleep "$1" & child_pid=$!; wait "$child_pid"; child_pid=""; }
# run_logged <log> <command...>
run_logged() {
  local log="$1" rc=0
  shift
  (cd "$ROOT" && exec "$@") >"$log" 2>&1 &
  child_pid=$!
  wait "$child_pid" || rc=$?
  child_pid=""
  return "$rc"
}

# 1. Build the Watch app for the watchOS simulator before any device boots.
trackex_guard_package_resolved
(cd "$ROOT" && xcodegen generate --quiet)
build_log="$work/xcodebuild-build.log"
run_logged "$build_log" xcodebuild build \
  -project Trackex.xcodeproj -scheme TrackexWatch -destination 'generic/platform=watchOS Simulator' \
  -derivedDataPath "$BUILD/xcode" -clonedSourcePackagesDirPath "$BUILD/xcode-packages" \
  CODE_SIGNING_ALLOWED=NO -quiet \
  || { tail -n 40 "$build_log" >&2; fail "xcodebuild build of TrackexWatch"; }
app="$BUILD/xcode/Build/Products/Debug-watchsimulator/TrackexWatch.app"
[ -d "$app" ] || fail "the build left no $app"

# 2. The watch simulator: the named device, created (not booted) only when it is missing; never erased.
udid="$(xcrun simctl list devices available | grep -F "    $SIM_NAME (" | head -n 1 \
  | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/' || true)"
if [ -z "$udid" ]; then
  # The newest watchOS runtime and, among the device types it supports, an Ultra (G's watch) if there is one.
  read -r runtime devtype <<<"$(xcrun simctl list runtimes available -j | python3 -I -c 'import json,sys
r=[x for x in json.load(sys.stdin)["runtimes"] if x["identifier"].split(".")[-1].startswith("watchOS-")]
r.sort(key=lambda x: x["identifier"])
if not r: print(""); raise SystemExit
t=[d["identifier"] for d in r[-1].get("supportedDeviceTypes", [])]
u=[i for i in t if "Ultra" in i]
print(r[-1]["identifier"], (u or t or [""])[-1])')"
  [ -n "$runtime" ] || fail "no watchOS simulator runtime is installed"
  [ -n "$devtype" ] || fail "no Apple Watch simulator device type is available"
  udid="$(xcrun simctl create "$SIM_NAME" "$devtype" "$runtime")" || fail "could not create simulator $SIM_NAME"
fi
shut_udid="$udid"

# 3. Simulator gate (DEC-023): wait, checking every 60 s, until no other simulator is booted and the
#    1-minute load is at most TRACKEX_WATCH_START_LOAD.
gate_waited=0
wait_for_simulator() {
  local now others reason
  while :; do
    now="$(load1)"
    others="$(other_booted)"
    if [ -n "$others" ]; then
      reason="another simulator is booted ($others)"
    elif above "$now" "$START_LOAD"; then
      reason="1-minute load $now is above TRACKEX_WATCH_START_LOAD $START_LOAD"
    else
      break
    fi
    if [ "$gate_waited" -ge "$GATE_TIMEOUT" ]; then
      echo "watch-shots: refused: $reason after $gate_waited s (TRACKEX_WATCH_GATE_TIMEOUT $GATE_TIMEOUT)" >&2
      exit 75
    fi
    echo "watch-shots: waiting for the simulator ($reason)"
    pause 60
    gate_waited=$((gate_waited + 60))
  done
}
# Fixed warm-up (DEC-025): TRACKEX_WATCH_WARMUP_MIN seconds after bootstatus without reading the load, in
# steps of at most 30 s; fails (status 1) as soon as another simulator is booted.
fixed_warm_up() {
  local left=$WARMUP_MIN step
  while [ "$left" -gt 0 ]; do
    [ -z "$(other_booted)" ] || return 1
    step=30
    [ "$left" -ge "$step" ] || step=$left
    pause "$step"
    left=$((left - step))
  done
  [ -z "$(other_booted)" ]
}
while :; do
  wait_for_simulator
  if ! booted_udids | grep -qxF "$udid"; then
    xcrun simctl boot "$udid"
  fi
  if [ -z "$(other_booted)" ]; then
    xcrun simctl bootstatus "$udid" -b >/dev/null &
    child_pid=$!
    wait "$child_pid"
    child_pid=""
    fixed_warm_up && break
  fi
  echo "watch-shots: another simulator came up; shutting down and waiting"
  xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
done

# 4. Settle: wait until the 1-minute load is at most TRACKEX_WATCH_SETTLE_LOAD, checking every 30 s.
waited=0
while :; do
  now="$(load1)"
  above "$now" "$SETTLE_LOAD" || break
  if [ "$waited" -ge "$SETTLE_TIMEOUT" ]; then
    echo "watch-shots: refused: 1-minute load $now still above TRACKEX_WATCH_SETTLE_LOAD $SETTLE_LOAD" \
      "after $waited s (TRACKEX_WATCH_SETTLE_TIMEOUT $SETTLE_TIMEOUT)" >&2
    exit 75
  fi
  pause 30
  waited=$((waited + 30))
done
echo "watch-shots: settled at $(date -u +%Y-%m-%dT%H:%M:%SZ)"

# 5. Install, launch and take the watch screen; then render the complication views.
#    Both launches pass debug-only arguments (App/Watch): `-trackex-skip-permission-prompts` leaves the
#    location and notification prompts unasked, which simctl cannot answer; `-trackex-render-complications`
#    makes the app write design-complication-<family>.png into its Documents folder.
# A failed render must not leave an earlier run's picture to be taken for this one: this run's outputs start empty,
# and so does the app's Documents folder the complications are copied from.
rm -f -- "$OUT"/design-watch.png "$OUT"/design-watch-location-off.png "$OUT"/design-watch-tracking.png \
  "$OUT"/design-complication-{circular,corner,rectangular,inline}.png
xcrun simctl install "$udid" "$app" || fail "could not install $app"
old_data="$(xcrun simctl get_app_container "$udid" "$WATCH_ID" data 2>/dev/null || true)"
[ -z "$old_data" ] || rm -f -- "$old_data"/Documents/design-complication-*.png
xcrun simctl launch "$udid" "$WATCH_ID" -trackex-skip-permission-prompts >/dev/null \
  || fail "could not launch $WATCH_ID"
pause 10
xcrun simctl io "$udid" screenshot "$OUT/design-watch.png" >/dev/null || fail "could not take the watch screen"
[ -s "$OUT/design-watch.png" ] || fail "design-watch.png is empty"
echo "watch-shots: wrote $OUT/design-watch.png"
xcrun simctl terminate "$udid" "$WATCH_ID" >/dev/null 2>&1 || true
xcrun simctl launch "$udid" "$WATCH_ID" -trackex-skip-permission-prompts -trackex-design-watch-location-off >/dev/null \
  || fail "could not launch $WATCH_ID to render location failure"
pause 10
xcrun simctl io "$udid" screenshot "$OUT/design-watch-location-off.png" >/dev/null \
  || fail "could not take the Watch location failure screen"
[ -s "$OUT/design-watch-location-off.png" ] || fail "design-watch-location-off.png is empty"
xcrun simctl terminate "$udid" "$WATCH_ID" >/dev/null 2>&1 || true
xcrun simctl launch "$udid" "$WATCH_ID" -trackex-skip-permission-prompts -trackex-design-watch-tracking >/dev/null \
  || fail "could not launch $WATCH_ID to render the tracking status"
pause 10
xcrun simctl io "$udid" screenshot "$OUT/design-watch-tracking.png" >/dev/null \
  || fail "could not take the Watch tracking screen"
[ -s "$OUT/design-watch-tracking.png" ] || fail "design-watch-tracking.png is empty"
echo "watch-shots: wrote $OUT/design-watch-tracking.png"
xcrun simctl terminate "$udid" "$WATCH_ID" >/dev/null 2>&1 || true
xcrun simctl launch "$udid" "$WATCH_ID" -trackex-skip-permission-prompts -trackex-render-complications >/dev/null \
  || fail "could not launch $WATCH_ID to render the complications"
pause 10
data="$(xcrun simctl get_app_container "$udid" "$WATCH_ID" data)" || fail "could not find the app data folder"
for family in circular corner rectangular inline; do
  f="$data/Documents/design-complication-$family.png"
  [ -s "$f" ] || fail "the app did not render the $family complication"
  cp "$f" "$OUT/design-complication-$family.png"
  echo "watch-shots: wrote $OUT/design-complication-$family.png"
done
xcrun simctl terminate "$udid" "$WATCH_ID" >/dev/null 2>&1 || true
ok=1
