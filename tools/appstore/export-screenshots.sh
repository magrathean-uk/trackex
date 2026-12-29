#!/usr/bin/env bash
# App Store screenshots from the sample data (docs/appstore/screenshots.md).
#   tools/appstore/export-screenshots.sh <output directory> [iphone|watch|all]
# iphone: builds the app and its UI test bundle under $CLEAN_DEV_BUILDS/trackex, creates a dedicated iPhone 17
#   Pro Max simulator (1320x2868), boots it once, sets the 9:41 status bar, runs only
#   TrackexAppStoreScreenshotTests with TRACKEX_APPSTORE_SHOTS=1 and exports its appstore-* attachments untouched
#   to <out>/originals/iphone/, and the app's "sample routes" log line (which trips Apple Maps routed) to
#   <out>/sample-routes.txt.
# watch: builds the Watch app, creates a dedicated Apple Watch Ultra simulator (422x514) and runs
#   tools/e2e/watch-shots.sh on it (watchOS refuses a status bar override, so the watch shows the real time); the status screen goes to <out>/originals/watch/appstore-watch-01-status.png
#   and the complication renders (not a store size) to <out>/complications/.
# TRACKEX_APPSTORE_DARK=1 also captures appstore-review-map-dark and appstore-review-day-dark (review pictures, not for the store) after the scenes.
# Both add entries to <out>/receipts.json (tools/appstore/receipts.py): path, size, SHA-256, build, commit, simulator.
#
# Each simulator is created by this run and deleted when the run ends, so every capture starts on a fresh
# phone that shows Welcome, and nothing is left behind. Load safety follows tools/e2e/ui-test.sh (DEC-021,
# DEC-023, DEC-025): the build comes first, the boot waits until the 1-minute load is at most
# TRACKEX_SHOTS_START_LOAD (default 12, checked every 60 s for at most TRACKEX_SHOTS_GATE_TIMEOUT, default 3600 s,
# exit 75 on timeout), then a fixed TRACKEX_SHOTS_WARMUP_MIN (default 300 s) and a settle wait until the load is
# at most TRACKEX_SHOTS_SETTLE_LOAD (default 12) for at most 600 s. The trap shuts down and deletes the device
# on EXIT, INT, TERM and HUP. Heavy: run no other build beside it.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
. "$ROOT/scripts/package-resolved-guard.sh"
usage() { echo "usage: tools/appstore/export-screenshots.sh <output directory> [iphone|watch|all]" >&2; exit 2; }
[ "$#" -ge 1 ] && [ "$#" -le 2 ] && [ -n "$1" ] || usage
WHAT="${2:-all}"
case "$WHAT" in iphone | watch | all) ;; *) usage ;; esac
if [ -z "${CLEAN_DEV_BUILDS:-}" ]; then
  echo "error: CLEAN_DEV_BUILDS is not set; build output must go under \$CLEAN_DEV_BUILDS/trackex" >&2
  exit 2
fi
OUT="$(mkdir -p -- "$1" 2>/dev/null && cd -- "$1" && pwd)" || { echo "error: cannot use '$1'" >&2; exit 2; }
BUILD="$CLEAN_DEV_BUILDS/trackex"
START_LOAD="${TRACKEX_SHOTS_START_LOAD:-12}"
SETTLE_LOAD="${TRACKEX_SHOTS_SETTLE_LOAD:-12}"
GATE_TIMEOUT="${TRACKEX_SHOTS_GATE_TIMEOUT:-3600}"
WARMUP_MIN="${TRACKEX_SHOTS_WARMUP_MIN:-300}"
PHONE_TYPE="com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro-Max"
RECEIPTS="$OUT/receipts.json"
# Untracked files count too: a new screen or test that is not committed yet is still in the capture.
COMMIT="$(git -C "$ROOT" rev-parse --short HEAD)"
[ -z "$(git -C "$ROOT" status --porcelain -- App Sources AppUITests)" ] || COMMIT="$COMMIT+changes"

say() { echo "appstore-shots: $*"; }
fail() { echo "appstore-shots: FAIL: $*" >&2; exit 1; }
load1() { sysctl -n vm.loadavg | awk '{print $2}'; }
above() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 > b + 0) }'; }

mkdir -p "$BUILD/e2e"
work="$(mktemp -d "$BUILD/e2e/appstore.XXXXXX")"
created=()
ok=0
cleanup() {
  local status=$? u
  set +e
  trap '' INT TERM HUP
  trackex_restore_package_resolved || [ "$status" -ne 0 ] || status=1
  for u in ${created[@]+"${created[@]}"}; do
    xcrun simctl shutdown "$u" >/dev/null 2>&1
    xcrun simctl delete "$u" >/dev/null 2>&1 && say "deleted simulator $u"
  done
  if [ "$status" -eq 0 ] && [ "$ok" = 1 ]; then rm -rf "$work"; say pass; else say "failed; scratch kept at $work" >&2; fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
trackex_guard_package_resolved

# newest_runtime <platform prefix, e.g. iOS- or watchOS->
newest_runtime() {
  xcrun simctl list runtimes available -j | python3 -I -c 'import json,sys
p=sys.argv[1]
r=[x["identifier"] for x in json.load(sys.stdin)["runtimes"] if x["identifier"].split(".")[-1].startswith(p) and "iPhone19" not in x["identifier"]]
print(sorted(r)[-1] if r else "")' "$1"
}

# boot_settled <udid>: gate on the load, boot, then the fixed warm-up and the settle wait.
boot_settled() {
  local udid="$1" waited=0 now
  while above "$(load1)" "$START_LOAD"; do
    [ "$waited" -lt "$GATE_TIMEOUT" ] || { echo "appstore-shots: refused: load above $START_LOAD after $waited s" >&2; exit 75; }
    say "waiting for the load to drop to $START_LOAD (now $(load1))"
    sleep 60
    waited=$((waited + 60))
  done
  xcrun simctl boot "$udid"
  xcrun simctl bootstatus "$udid" -b >/dev/null
  sleep "$WARMUP_MIN"
  waited=0
  while now="$(load1)"; above "$now" "$SETTLE_LOAD"; do
    [ "$waited" -lt 600 ] || { echo "appstore-shots: refused: load $now still above $SETTLE_LOAD" >&2; exit 75; }
    sleep 30
    waited=$((waited + 30))
  done
  say "settled at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

clean_status_bar() {
  xcrun simctl status_bar "$1" override --time "9:41" --batteryState charged --batteryLevel 100 \
    --wifiBars 3 --cellularMode active --cellularBars 4 --dataNetwork wifi >/dev/null 2>&1 \
    || say "note: the status bar override was refused on $1"
}

capture_iphone() {
  local runtime udid log app build
  runtime="$(newest_runtime iOS-)"
  [ -n "$runtime" ] || fail "no iOS simulator runtime is installed"
  udid="$(xcrun simctl create "trackex-appstore-iphone-$$" "$PHONE_TYPE" "$runtime")" || fail "could not create the iPhone simulator"
  created+=("$udid")
  say "iPhone simulator $udid ($PHONE_TYPE, $runtime)"

  (cd "$ROOT" && xcodegen generate --quiet)
  log="$work/build.log"
  (cd "$ROOT" && xcodebuild build-for-testing -project Trackex.xcodeproj -scheme Trackex -destination "id=$udid" \
    -derivedDataPath "$BUILD/xcode" -clonedSourcePackagesDirPath "$BUILD/xcode-packages" \
    -only-testing:TrackexAppUITests/TrackexAppStoreScreenshotTests -quiet) >"$log" 2>&1 \
    || { tail -n 40 "$log" >&2; fail "xcodebuild build-for-testing (log $log)"; }
  app="$BUILD/xcode/Build/Products/Debug-iphonesimulator/Trackex.app"
  build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Info.plist") ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Info.plist")), Debug"

  boot_settled "$udid"
  clean_status_bar "$udid"

  log="$work/test.log"
  (cd "$ROOT" && env TEST_RUNNER_TRACKEX_APPSTORE_SHOTS=1 TEST_RUNNER_TRACKEX_APPSTORE_DARK="${TRACKEX_APPSTORE_DARK:-0}" xcodebuild test-without-building -project Trackex.xcodeproj \
    -scheme Trackex -destination "id=$udid" -derivedDataPath "$BUILD/xcode" \
    -only-testing:TrackexAppUITests/TrackexAppStoreScreenshotTests -resultBundlePath "$work/run.xcresult" \
    -parallel-testing-enabled NO -test-timeouts-enabled YES -maximum-test-execution-time-allowance 900) >"$log" 2>&1 \
    || { grep -E "error:|failed|Test Case" "$log" | tail -n 30 >&2; fail "TrackexAppStoreScreenshotTests (log $log)"; }
  grep -qE "Test Case .*testCaptureAppStoreScenes.* passed" "$log" || fail "the capture test did not run (skipped?); log $log"

  mkdir -p "$work/attachments"
  xcrun xcresulttool export attachments --path "$work/run.xcresult" --output-path "$work/attachments" >"$work/xcresulttool.log" 2>&1 \
    || { tail -n 20 "$work/xcresulttool.log" >&2; fail "xcresulttool export attachments"; }
  # Which trips were routed by Apple Maps in this capture (the rest used the baked OpenStreetMap lines).
  xcrun simctl spawn "$udid" log show --last 1h --style compact \
    --predicate 'subsystem == "com.magrathean.trackex" AND category == "sample"' >"$work/sample-routes.log" 2>&1 || true
  grep -h "sample routes:" "$work/sample-routes.log" | tail -n 1 >"$OUT/sample-routes.txt" || true
  say "$(cat "$OUT/sample-routes.txt" 2>/dev/null || echo "no sample routes line in the log")"
  rm -rf "$OUT/originals/iphone"
  python3 -I "$ROOT/tools/appstore/receipts.py" export "$work/attachments" "$OUT/originals/iphone"
  python3 -I "$ROOT/tools/appstore/receipts.py" receipts "$OUT/originals/iphone" "$RECEIPTS" --kind iphone \
    --build "$build" --commit "$COMMIT" --device "iPhone 17 Pro Max" --runtime "${runtime##*.}"
  # watch-shots.sh waits while any other simulator is booted.
  xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
}

capture_watch() {
  local runtime devtype devname udid name="trackex-appstore-watch-$$" app build log
  runtime="$(newest_runtime watchOS-)"
  [ -n "$runtime" ] || fail "no watchOS simulator runtime is installed"
  devtype="$(xcrun simctl list runtimes available -j | python3 -I -c 'import json,sys
r=[x for x in json.load(sys.stdin)["runtimes"] if x["identifier"]==sys.argv[1]][0]
t=sorted((d["identifier"], d["name"]) for d in r.get("supportedDeviceTypes",[]) if "Ultra" in d["identifier"])
print("\t".join(t[-1]) if t else "")' "$runtime")"
  devname="${devtype#*$'\t'}"
  devtype="${devtype%%$'\t'*}"
  [ -n "$devtype" ] || fail "no Apple Watch Ultra simulator type is available"
  udid="$(xcrun simctl create "$name" "$devtype" "$runtime")" || fail "could not create the watch simulator"
  created+=("$udid")
  say "watch simulator $udid ($devtype, $runtime)"
  # Built before any boot, with the same command as watch-shots.sh, whose own build is then a no-op.
  (cd "$ROOT" && xcodegen generate --quiet)
  log="$work/watch-build.log"
  (cd "$ROOT" && xcodebuild build -project Trackex.xcodeproj -scheme TrackexWatch \
    -destination 'generic/platform=watchOS Simulator' -derivedDataPath "$BUILD/xcode" \
    -clonedSourcePackagesDirPath "$BUILD/xcode-packages" CODE_SIGNING_ALLOWED=NO -quiet) >"$log" 2>&1 \
    || { tail -n 40 "$log" >&2; fail "xcodebuild build of TrackexWatch (log $log)"; }
  TRACKEX_WATCH_SIM_NAME="$name" "$ROOT/tools/e2e/watch-shots.sh" "$work/watch" \
    || fail "tools/e2e/watch-shots.sh"
  rm -rf "$OUT/originals/watch" "$OUT/complications"
  mkdir -p "$OUT/originals/watch" "$OUT/complications"
  cp "$work/watch/design-watch-tracking.png" "$OUT/originals/watch/appstore-watch-01-status.png"
  cp "$work/watch"/design-complication-*.png "$OUT/complications/"
  app="$BUILD/xcode/Build/Products/Debug-watchsimulator/TrackexWatch.app"
  build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Info.plist") ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Info.plist")), Debug"
  python3 -I "$ROOT/tools/appstore/receipts.py" receipts "$OUT/originals/watch" "$RECEIPTS" --kind watch \
    --build "$build" --commit "$COMMIT" --device "$devname" --runtime "${runtime##*.}"
}

case "$WHAT" in
  iphone) capture_iphone ;;
  watch) capture_watch ;;
  all) capture_iphone; capture_watch ;;
esac
ok=1
