#!/usr/bin/env bash
# UI tests of the iPhone app against a scratch hub on loopback.
#   tools/e2e/ui-test.sh
# Builds trackex-hub and the app with its UI test bundle under $CLEAN_DEV_BUILDS/trackex, boots a dedicated
# simulator once, starts a scratch hub, loads six fixture days into it through the hub API, pairs the app
# by pasting the hub's invitation in the test, and runs AppUITests: the map shows routes, each period
# filter changes the visible day count, the speed switch shows the legend, a tapped route opens its day and
# delete-this-day removes it. Afterwards it asks the hub whether that day is gone.
#
# The suite ends with Reset Trackex. The script then looks at what the reset left in the app's data container
# (tools/e2e/reset_check.py), allows Location for real, plays a synthetic route into the simulator and starts one
# more test on the same device: the app pairs again with a new invitation, must not bring the old zone back, and
# records the route. The hub must hold points of it at the end. TRACKEX_UI_ONLY without the reset test leaves this out.
#
# Load safety (DEC-021): the script builds for testing first, then boots the prepared device once and
# waits for `simctl bootstatus -b`; the device is erased only when TRACKEX_UI_FRESH=1 or the script just
# created it (otherwise the app is uninstalled and the simulator Keychain reset, so pairing starts empty).
# Parallel testing is off and the test call has per-test timeouts. TRACKEX_UI_TIMEOUT (default 1500 s)
# bounds the whole run and kills the xcodebuild child. A sampler records the 1-minute load every 5 s; on
# exit the script prints `ui-test: peak load N` and fails when the peak after settle exceeds
# TRACKEX_UI_MAX_LOAD (default 30). The trap covers EXIT, INT, TERM and HUP and shuts the device down on
# every path. The scratch directory (logs, load.txt, procs.txt) is kept on failure.
#
# Warm-up (DEC-022, DEC-025): after `simctl bootstatus -b` the script first waits a fixed
# TRACKEX_UI_WARMUP_MIN seconds (default 300) without reading the load for the settle decision (the sampler
# keeps writing load.txt), because the 1-minute load lags the boot spike. Then it waits until the 1-minute
# load is at most TRACKEX_UI_SETTLE_LOAD (default 12), checking every 30 s for at most
# TRACKEX_UI_SETTLE_TIMEOUT (default 600 s, counted from the end of the fixed wait); on timeout it shuts the
# device down and exits 75. Uninstall, install and tests start only after it settles. It prints
# `ui-test: boot peak N` (boot to settle, the fixed wait included), `ui-test: settled at <UTC time> after
# N s` (counted from bootstatus) and `ui-test: peak load N` (settle to the end); TRACKEX_UI_MAX_LOAD applies
# only from settle to the end.
# load.txt lines are `<UTC time> <phase> <load>` with phase build, wait, boot or run. A process sampler
# writes `<UTC time> <pid> <%cpu> <name>` of processes matching simruntime or CoreSimulator every 5 s to
# procs.txt.
# TRACKEX_UI_SIM_NAME names the simulator (default trackex-ui-test); TRACKEX_UI_UDID picks one by UDID.
#
# Shared simulator (DEC-023, narrowed by DEC-063): immediately before `simctl boot` the script waits, only
# with TRACKEX_UI_EXCLUSIVE=1, until no simulator other than its own device is booted, and always until the 1-minute load is at most TRACKEX_UI_START_LOAD (default 12),
# printing `ui-test: waiting for the simulator (<reason>)` and checking every 60 s, for at most
# TRACKEX_UI_GATE_TIMEOUT (default 3600 s); on timeout it exits 75 without booting. Right after the boot,
# and every 30 s during the fixed warm-up wait, it checks again; if another simulator came up it shuts its
# own device down and goes back to waiting, within the same gate timeout, then boots and warms up afresh. Waiting does not count against TRACKEX_UI_TIMEOUT: the watchdog is paused while
# the script waits. load.txt samples taken while waiting carry phase wait.
#
# Design screenshots (DEC-027): when TRACKEX_UI_SHOTS names a directory (created if missing), the test call
# writes a result bundle and, after the tests (also when they fail), `xcrun xcresulttool export attachments`
# exports the run's attachments; each PNG lands in that directory named after its attachment, for example
# design-map.png, and the script prints `ui-test: shot <file>` for each. A failed export, or a run without a
# PNG attachment, fails the script. Without TRACKEX_UI_SHOTS nothing changes: no result bundle, no export.
#
# App unit tests: TRACKEX_UI_APP_TESTS=1 also builds and runs the hosted TrackexTests bundle (AppTests/) in
# the same run on the same booted device, so the app's unit tests need no second simulator.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
. "$ROOT/scripts/package-resolved-guard.sh"
[ "$#" -eq 0 ] || { echo "usage: tools/e2e/ui-test.sh" >&2; exit 2; }
if [ -z "${CLEAN_DEV_BUILDS:-}" ]; then
  echo "error: CLEAN_DEV_BUILDS is not set; build output must go under \$CLEAN_DEV_BUILDS/trackex" >&2
  exit 2
fi
BUILD="$CLEAN_DEV_BUILDS/trackex"
BUNDLE_ID="com.magrathean.trackex"
SIM_NAME="${TRACKEX_UI_SIM_NAME:-trackex-ui-test}"
TIMEOUT="${TRACKEX_UI_TIMEOUT:-1500}"
MAX_LOAD="${TRACKEX_UI_MAX_LOAD:-30}"
START_LOAD="${TRACKEX_UI_START_LOAD:-12}"
SETTLE_LOAD="${TRACKEX_UI_SETTLE_LOAD:-12}"
SETTLE_TIMEOUT="${TRACKEX_UI_SETTLE_TIMEOUT:-600}"
WARMUP_MIN="${TRACKEX_UI_WARMUP_MIN:-300}"
GATE_TIMEOUT="${TRACKEX_UI_GATE_TIMEOUT:-3600}"
FRESH="${TRACKEX_UI_FRESH:-0}"
SHOTS="${TRACKEX_UI_SHOTS:-}"
only_testing=(-only-testing:TrackexAppUITests)
after_reset=(-only-testing:TrackexAppUITests/TrackexAppUITests/testAfterResetTheAppRecordsAndUploads)
expect_day_deleted=1
expect_reset=1
# TRACKEX_UI_ONLY narrows the run to named tests, comma-separated (e.g. TrackexAppUITests/testStatesAndFocus).
if [ -n "${TRACKEX_UI_ONLY:-}" ]; then
  only_testing=()
  expect_day_deleted=0
  expect_reset=0
  IFS=, read -r -a only_names <<<"$TRACKEX_UI_ONLY"
  for name in "${only_names[@]}"; do
    only_testing+=("-only-testing:TrackexAppUITests/$name")
    case "$name" in
      TrackexAppUITests|TrackexAppUITests/testMapDaysSettingsAndDeletion) expect_day_deleted=1 ;;
    esac
    case "$name" in
      TrackexAppUITests|TrackexAppUITests/testZResetTrackexReturnsToWelcome) expect_reset=1 ;;
    esac
  done
fi
[ "${TRACKEX_UI_APP_TESTS:-0}" = 1 ] && only_testing+=(-only-testing:TrackexTests)
[[ "$TIMEOUT" =~ ^[1-9][0-9]*$ ]] || { echo "error: TRACKEX_UI_TIMEOUT must be whole seconds" >&2; exit 2; }
[[ "$SETTLE_TIMEOUT" =~ ^[0-9]+$ ]] || { echo "error: TRACKEX_UI_SETTLE_TIMEOUT must be whole seconds" >&2; exit 2; }
[[ "$WARMUP_MIN" =~ ^[0-9]+$ ]] || { echo "error: TRACKEX_UI_WARMUP_MIN must be whole seconds" >&2; exit 2; }
[[ "$GATE_TIMEOUT" =~ ^[0-9]+$ ]] || { echo "error: TRACKEX_UI_GATE_TIMEOUT must be whole seconds" >&2; exit 2; }
for v in "$MAX_LOAD" "$START_LOAD" "$SETTLE_LOAD"; do
  [[ "$v" =~ ^[0-9]+(\.[0-9]+)?$ ]] || { echo "error: load limits must be numbers, got '$v'" >&2; exit 2; }
done
if [ -n "$SHOTS" ]; then
  SHOTS="$(mkdir -p -- "$SHOTS" 2>/dev/null && cd -- "$SHOTS" && pwd)" \
    || { echo "error: TRACKEX_UI_SHOTS must name a directory, got '$TRACKEX_UI_SHOTS'" >&2; exit 2; }
fi
fail() { echo "ui-test: FAIL: $*" >&2; exit 1; }
load1() { sysctl -n vm.loadavg | awk '{print $2}'; }
above() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 > b + 0) }'; }
find_device() {
  xcrun simctl list devices available | grep -F "    $SIM_NAME (" | head -n 1 \
    | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/' || true
}
booted_udids() { xcrun simctl list devices booted | sed -nE 's/.*\(([0-9A-F-]{36})\) \(Booted\).*/\1/p'; }

# DEC-063: one reused simulator per project, not per Mac; other projects' simulators are ignored unless
# TRACKEX_UI_EXCLUSIVE=1 asks for the old one-per-Mac wait (DEC-023).
other_booted() {
  [ "${TRACKEX_UI_EXCLUSIVE:-0}" = 1 ] || return 0
  booted_udids | grep -vxF "${udid:-none}" | tr '\n' ' ' | sed 's/ $//' || true
}

udid="${TRACKEX_UI_UDID:-$(find_device)}"

mkdir -p "$BUILD/e2e"
work="$(mktemp -d "$BUILD/e2e/ui.XXXXXX")"
hub_pid=""
xcb_pid=""
sampler_pid=""
watchdog_pid=""
gate_sleep_pid=""
shut_udid=""
run_started=$SECONDS
paused=0
ok=0
phase=build
set_phase() { phase="$1"; echo "$1" >"$work/phase"; }
set_phase build
# sample_load: one `<UTC time> <phase> <load>` line for load.txt.
sample_load() { echo "$(date -u +%H:%M:%S) $(cat "$work/phase" 2>/dev/null || echo "$phase") $(load1)"; }
# peak_of <phase>: the highest load sampled in that phase, empty when there is none.
peak_of() { awk -v p="$1" '$2 == p { print $3 }' "$work/load.txt" 2>/dev/null | sort -n | tail -n 1; }
cleanup() {
  local status=$?
  set +e
  trap '' INT TERM HUP USR1
  [ -z "$watchdog_pid" ] || kill "$watchdog_pid" 2>/dev/null
  [ -z "$gate_sleep_pid" ] || kill "$gate_sleep_pid" 2>/dev/null
  if [ -n "$xcb_pid" ] && kill -0 "$xcb_pid" 2>/dev/null; then
    echo "ui-test: stopping xcodebuild (pid $xcb_pid)" >&2
    pkill -TERM -P "$xcb_pid" 2>/dev/null
    kill -TERM "$xcb_pid" 2>/dev/null
    for _ in $(seq 1 20); do kill -0 "$xcb_pid" 2>/dev/null || break; sleep 0.5; done
    kill -0 "$xcb_pid" 2>/dev/null && { pkill -KILL -P "$xcb_pid" 2>/dev/null; kill -KILL "$xcb_pid" 2>/dev/null; }
    wait "$xcb_pid" 2>/dev/null
  fi
  [ -z "$hub_pid" ] || { kill "$hub_pid" 2>/dev/null; wait "$hub_pid" 2>/dev/null; }
  [ -z "$shut_udid" ] || xcrun simctl shutdown "$shut_udid" >/dev/null 2>&1
  trackex_restore_package_resolved || [ "$status" -ne 0 ] || status=1
  if [ -n "$sampler_pid" ]; then
    kill "$sampler_pid" 2>/dev/null
    wait "$sampler_pid" 2>/dev/null
    sample_load >>"$work/load.txt" 2>/dev/null
    [ "$phase" != boot ] || echo "ui-test: boot peak $(peak_of boot)"
    if [ "$phase" = run ]; then
      local peak
      peak="$(peak_of run)"
      echo "ui-test: peak load ${peak:-unknown}"
      if [ -z "$peak" ] || above "$peak" "$MAX_LOAD"; then
        echo "ui-test: FAIL: peak load ${peak:-unknown} exceeds TRACKEX_UI_MAX_LOAD $MAX_LOAD" >&2
        [ "$status" -ne 0 ] || status=1
      fi
    else
      echo "ui-test: peak load none (the load never settled; TRACKEX_UI_MAX_LOAD applies from settle)"
    fi
  fi
  if [ "$status" -eq 0 ] && [ "$ok" = 1 ]; then
    rm -rf "$work"
    echo "ui-test: pass"
  else
    echo "ui-test: failed; scratch kept at $work" >&2
    echo "ui-test: process samples at $work/procs.txt" >&2
    [ "$status" -ne 0 ] || status=1
  fi
  exit "$status"
}
on_signal() { echo "ui-test: FAIL: $2" >&2; exit "$1"; }
trap cleanup EXIT
trap 'on_signal 130 "interrupted (INT)"' INT
trap 'on_signal 143 "terminated (TERM)"' TERM
trap 'on_signal 129 "hangup (HUP)"' HUP
trap 'on_signal 124 "overall timeout of ${TIMEOUT} s (TRACKEX_UI_TIMEOUT) reached"' USR1

# Sampler, every 5 s: the 1-minute load with the phase into load.txt, and the simulator processes
# (time, pid, %cpu, name of those matching simruntime or CoreSimulator) into procs.txt. It holds none of the
# script's own output: its last sleep outlives it, and a caller that reads the output would wait for that sleep.
: >"$work/procs.txt"
(while :; do
  sample_load >>"$work/load.txt"
  ps -Ao pid=,pcpu=,comm= | awk -v t="$(date -u +%H:%M:%S)" '/simruntime|CoreSimulator/ {
    pid = $1; cpu = $2; $1 = ""; $2 = ""; sub(/^ +/, ""); print t, pid, cpu, $0 }' >>"$work/procs.txt"
  sleep 5
done) >/dev/null 2>&1 &
sampler_pid=$!
# Watchdog: after TIMEOUT seconds of run time it signals the script, then stops whatever child it is
# waiting on. Time spent waiting for the simulator (paused) does not count.
start_watchdog() {
  local left=$((TIMEOUT - (SECONDS - run_started - paused)))
  [ "$left" -ge 1 ] || left=1
  perl -e 'sleep $ARGV[0]; kill "USR1", $ARGV[1]; sleep 1; exec "pkill", "-TERM", "-P", $ARGV[1]' "$left" "$$" &
  watchdog_pid=$!
}
stop_watchdog() {
  [ -n "$watchdog_pid" ] || return 0
  kill "$watchdog_pid" 2>/dev/null || true
  wait "$watchdog_pid" 2>/dev/null || true
  watchdog_pid=""
}
start_watchdog

# xcodebuild runs as a tracked background child so the traps and the watchdog can stop it.
# run_logged <log> <command...>
run_logged() {
  local log="$1" rc=0
  shift
  (cd "$ROOT" && exec "$@") >"$log" 2>&1 &
  xcb_pid=$!
  wait "$xcb_pid" || rc=$?
  xcb_pid=""
  return "$rc"
}

# 1. Hub binary.
hub_bin="${TRACKEX_HUB_BIN:-}"
if [ -z "$hub_bin" ]; then
  CARGO_TARGET_DIR="$BUILD/hub-target" cargo build --quiet --manifest-path "$ROOT/hub/Cargo.toml" --bin trackex-hub
  hub_bin="$BUILD/hub-target/debug/trackex-hub"
fi

# 2. Simulator: the prepared device, created (not booted) only when it is missing.
created=0
if [ -z "$udid" ]; then
  runtime="$(xcrun simctl list runtimes available -j | python3 -I -B "$ROOT/tools/e2e/newest_runtime.py" iOS)"
  [ -n "$runtime" ] || fail "no iOS simulator runtime is installed"
  udid="$(xcrun simctl create "$SIM_NAME" "iPhone 17" "$runtime")" || fail "could not create simulator $SIM_NAME"
  created=1
fi
shut_udid="$udid"

# 3. Build the app and the UI test bundle before the device boots.
trackex_guard_package_resolved
(cd "$ROOT" && xcodegen generate --quiet)
build_log="$work/xcodebuild-build.log"
run_logged "$build_log" xcodebuild build-for-testing \
  -project Trackex.xcodeproj -scheme Trackex -destination "id=$udid" \
  -derivedDataPath "$BUILD/xcode" -clonedSourcePackagesDirPath "$BUILD/xcode-packages" \
  -parallel-testing-enabled NO -maximum-concurrent-test-simulator-destinations 1 \
  "${only_testing[@]}" "${after_reset[@]}" -quiet \
  || { tail -n 40 "$build_log" >&2; fail "xcodebuild build-for-testing"; }

# 4. Boot once and wait for it. Erase only on request or for a device created just now; otherwise clear
#    the app and the simulator Keychain so pairing starts empty without first-boot work.
if [ "$FRESH" = 1 ] || [ "$created" = 1 ]; then
  xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
  xcrun simctl erase "$udid"
fi
# 4a. Simulator gate (DEC-023): wait, checking every 60 s, until no other simulator is booted and the
#     1-minute load is at most TRACKEX_UI_START_LOAD; the watchdog is paused meanwhile. After the boot,
#     and during the fixed warm-up wait, check again and go back to waiting if another simulator came up.
gate_waited=0
wait_for_simulator() {
  local now others reason pause_from=$SECONDS
  stop_watchdog
  set_phase wait
  while :; do
    now="$(load1)"
    echo "$(date -u +%H:%M:%S) wait $now" >>"$work/load.txt"
    others="$(other_booted)"
    if [ -n "$others" ]; then
      reason="another simulator is booted ($others)"
    elif above "$now" "$START_LOAD"; then
      reason="1-minute load $now is above TRACKEX_UI_START_LOAD $START_LOAD"
    else
      break
    fi
    if [ "$gate_waited" -ge "$GATE_TIMEOUT" ]; then
      echo "ui-test: refused: $reason after $gate_waited s (TRACKEX_UI_GATE_TIMEOUT $GATE_TIMEOUT)" >&2
      exit 75
    fi
    echo "ui-test: waiting for the simulator ($reason)"
    sleep 60 &
    gate_sleep_pid=$!
    wait "$gate_sleep_pid"
    gate_sleep_pid=""
    gate_waited=$((gate_waited + 60))
  done
  paused=$((paused + SECONDS - pause_from))
  start_watchdog
}
# 4b. Fixed warm-up (DEC-025): TRACKEX_UI_WARMUP_MIN seconds after bootstatus without reading the load,
#     in steps of at most 30 s; fails (status 1) as soon as another simulator is booted.
fixed_warm_up() {
  local left=$WARMUP_MIN step
  while [ "$left" -gt 0 ]; do
    [ -z "$(other_booted)" ] || return 1
    step=30
    [ "$left" -ge "$step" ] || step=$left
    sleep "$step" &
    gate_sleep_pid=$!
    wait "$gate_sleep_pid"
    gate_sleep_pid=""
    left=$((left - step))
  done
  [ -z "$(other_booted)" ]
}
while :; do
  wait_for_simulator
  set_phase boot
  if ! booted_udids | grep -qxF "$udid"; then
    xcrun simctl boot "$udid"
  fi
  if [ -z "$(other_booted)" ]; then
    xcrun simctl bootstatus "$udid" -b >/dev/null
    booted_at=$SECONDS
    fixed_warm_up && break
  fi
  echo "ui-test: another simulator came up; shutting down and waiting"
  xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
done

# 4c. Settle: wait until the boot load settles, checking every 30 s, before anything touches the device.
waited=0
while :; do
  now="$(load1)"
  echo "$(date -u +%H:%M:%S) boot $now" >>"$work/load.txt"
  above "$now" "$SETTLE_LOAD" || break
  if [ "$waited" -ge "$SETTLE_TIMEOUT" ]; then
    echo "ui-test: refused: 1-minute load $now still above TRACKEX_UI_SETTLE_LOAD $SETTLE_LOAD" \
      "after $waited s (TRACKEX_UI_SETTLE_TIMEOUT $SETTLE_TIMEOUT)" >&2
    exit 75
  fi
  sleep 30
  waited=$((waited + 30))
done
echo "ui-test: boot peak $(peak_of boot)"
set_phase run
echo "ui-test: settled at $(date -u +%Y-%m-%dT%H:%M:%SZ) after $((SECONDS - booted_at)) s"

if [ "$FRESH" != 1 ] && [ "$created" != 1 ]; then
  xcrun simctl uninstall "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true
  xcrun simctl keychain "$udid" reset
fi

# 5. Scratch hub.
port="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
mkdir -p "$work/hub/data"
chmod 700 "$work/hub/data"  # the hub refuses a state directory other users can open
printf 'bind = "127.0.0.1:%s"\ndatabase = "%s/hub/data/trackex.sqlite"\n' "$port" "$work" >"$work/hub/hub.toml"
"$hub_bin" --config "$work/hub/hub.toml" serve >"$work/hub.log" 2>&1 &
hub_pid=$!
for _ in $(seq 1 200); do
  grep -q "listening on" "$work/hub.log" 2>/dev/null && break
  kill -0 "$hub_pid" 2>/dev/null || { cat "$work/hub.log" >&2; fail "hub exited at start"; }
  sleep 0.1
done
grep -q "listening on" "$work/hub.log" || fail "hub did not report listening"
HUB_CFG="$work/hub/hub.toml"

# 6. Fixture days through the hub API: one in 2024 and five in 2025 (three in June, latest 2025-06-16).
seed_invite="$("$hub_bin" --config "$HUB_CFG" invite)"
SEED_INVITE="$seed_invite" python3 -I - "$work" <<'PY'
import json, math, os, ssl, sys, urllib.request
invite = json.loads(os.environ["SEED_INVITE"])
ctx = ssl.create_default_context()
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE  # scratch hub on loopback; the app itself pins the certificate

def call(method, path, body=None, token=None):
    req = urllib.request.Request(invite["hub_url"] + path, method=method,
                                 data=None if body is None else json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    if token:
        req.add_header("Authorization", "Bearer " + token)
    with urllib.request.urlopen(req, context=ctx, timeout=20) as reply:
        return json.loads(reply.read() or b"null")

token = call("POST", "/v1/pair", {"code": invite["code"], "device_name": "ui-test seed"})["token"]
days = ["2024-03-10", "2025-05-04", "2025-05-20", "2025-06-02", "2025-06-15", "2025-06-16"]
for index, day in enumerate(days):
    features = []
    for i in range(60):
        # A straight 3 km route heading north-east; the speed rises and falls so the colours differ.
        t = i / 59
        total = i * 30
        features.append({"type": "Feature",
            "geometry": {"type": "Point", "coordinates": [-0.14 + 0.04 * t, 51.50 + 0.02 * t]},
            "properties": {"timestamp": "%sT%02d:%02d:%02dZ" % (day, 8 + total // 3600, total // 60 % 60, total % 60),
                           "speed": round(2 + 10 * math.sin(math.pi * t), 2), "horizontal_accuracy": 5,
                           "altitude": 20, "course": 45, "device_id": "ui-test-seed",
                           "trackex_source": "phone"}})
    assert call("POST", "/v1/ingest/overland", {"locations": features}, token) == {"result": "ok"}
listed = call("GET", "/v1/days?from=2024-01-01&to=2025-12-31", token=token)["days"]
assert [d["date"] for d in listed] == days, listed
with open(os.path.join(sys.argv[1], "token"), "w") as f:
    f.write(token)
PY

# 7. Pair the app: a second, single-use invitation that the test pastes in.
app_invite="$("$hub_bin" --config "$HUB_CFG" invite)"
printf '%s' "$app_invite" | python3 -c 'import json,sys;json.load(sys.stdin)' || fail "unexpected invite output"

# export_shots <result bundle> <directory>: exports the run's attachments and copies each PNG to
# <directory>/<attachment name>.png and each text attachment (an accessibility audit report) to
# <directory>/<attachment name>.txt. Fails when the export fails or the run holds no PNG attachment.
export_shots() {
  local raw="$work/attachments"
  rm -rf "$raw"
  mkdir -p "$raw"
  xcrun xcresulttool export attachments --path "$1" --output-path "$raw" >"$work/xcresulttool.log" 2>&1 \
    || { tail -n 20 "$work/xcresulttool.log" >&2; return 1; }
  python3 -I - "$raw" "$2" <<'PY'
import json, os, re, shutil, sys
raw, out = sys.argv[1], sys.argv[2]
with open(os.path.join(raw, "manifest.json")) as f:
    manifest = json.load(f)
count = 0
for test in manifest:
    for item in test.get("attachments", []):
        exported, suggested = item["exportedFileName"], item["suggestedHumanReadableName"]
        ext = os.path.splitext(exported)[1].lower()
        if ext not in (".png", ".txt"):
            continue
        # Xcode suggests <attachment name>_<index>_<UUID>.<ext>; keep the attachment name.
        match = re.match(r"^(.+?)_[0-9]+_[0-9A-F-]{36}\.(png|txt)$", suggested, re.IGNORECASE)
        name = match.group(1) if match else os.path.splitext(suggested)[0]
        name = re.sub(r"[^A-Za-z0-9._-]", "_", name).lstrip(".") or "attachment"
        shutil.copyfile(os.path.join(raw, exported), os.path.join(out, name + ext))
        print("ui-test: shot " + name + ext)
        count += ext == ".png"
if count == 0:
    sys.exit("ui-test: the run holds no PNG attachment")
PY
}

# 8. Motion is granted up front; the test answers the other system alerts. Then the tests, one at a time
#    with per-test time allowances; with TRACKEX_UI_SHOTS the run also writes a result bundle.
xcrun simctl privacy "$udid" grant motion "$BUNDLE_ID" || true
# TRACKEX_UI_APPEARANCE (light or dark) sets the simulator's appearance before the tests; XCUIDevice's
# appearance setter does not change it on every runtime, so a dark design pass sets it here.
case "${TRACKEX_UI_APPEARANCE:-}" in
  "") ;;
  light | dark) xcrun simctl ui "$udid" appearance "$TRACKEX_UI_APPEARANCE" || fail "could not set the appearance" ;;
  *) fail "TRACKEX_UI_APPEARANCE must be light or dark" ;;
esac
# run_ui_tests <log> <NAME=value> <-only-testing arguments...>: one test call; $status is its exit status.
# NAME=value goes to the test runner, which reads it without the TEST_RUNNER_ prefix.
run_ui_tests() {
  local log="$1" variable="$2"
  shift 2
  status=0
  run_logged "$log" env "$variable" xcodebuild test-without-building \
    -project Trackex.xcodeproj -scheme Trackex -destination "id=$udid" \
    -derivedDataPath "$BUILD/xcode" "$@" ${shots_args[@]+"${shots_args[@]}"} \
    -parallel-testing-enabled NO -maximum-concurrent-test-simulator-destinations 1 \
    -test-timeouts-enabled YES -default-test-execution-time-allowance 120 \
    -maximum-test-execution-time-allowance 300 -collect-test-diagnostics never || status=$?
}
# require_tests <log>: fails when the test call before it failed, else names the last results.
require_tests() {
  if [ "$status" -ne 0 ]; then
    grep -E "error:|failed|Test Case" "$1" | tail -n 30 >&2 || tail -n 30 "$1" >&2
    fail "AppUITests (log $1)"
  fi
  grep -E "Test Case .* (passed|failed)" "$1" | tail -n 5
}
test_log="$work/xcodebuild-test.log"
shots_args=()
[ -z "$SHOTS" ] || shots_args=(-resultBundlePath "$work/run.xcresult")
run_ui_tests "$test_log" TEST_RUNNER_TRACKEX_INVITE="$app_invite" "${only_testing[@]}"
shots_ok=1
if [ -n "$SHOTS" ]; then
  export_shots "$work/run.xcresult" "$SHOTS" || shots_ok=0
fi
require_tests "$test_log"
[ "$shots_ok" = 1 ] || fail "could not export the screenshots to $SHOTS (TRACKEX_UI_SHOTS)"

# 9. The hub confirms the selected tests' data changes. A reset-only run keeps all six days.
TOKEN="$(cat "$work/token")" HUB_URL="$(printf '%s' "$app_invite" | python3 -c 'import json,sys;print(json.load(sys.stdin)["hub_url"])')" EXPECT_DAY_DELETED="$expect_day_deleted" python3 -I - <<'PY' || fail "unexpected days on hub after UI tests"
import json, os, ssl, urllib.request
ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
req = urllib.request.Request(os.environ["HUB_URL"] + "/v1/days?from=2024-01-01&to=2025-12-31",
                             headers={"Authorization": "Bearer " + os.environ["TOKEN"]})
days = [d["date"] for d in json.loads(urllib.request.urlopen(req, context=ctx, timeout=20).read())["days"]]
expected = ["2024-03-10", "2025-05-04", "2025-05-20", "2025-06-02", "2025-06-15"]
if os.environ["EXPECT_DAY_DELETED"] == "0":
    expected.append("2025-06-16")
assert days == expected, days
print("ui-test: hub holds", len(days), "expected days")
PY

# 10. What the reset left on the phone. The app is stopped first, so its store is not being written.
if [ "$expect_reset" = 1 ]; then
  xcrun simctl terminate "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true
  container="$(xcrun simctl get_app_container "$udid" "$BUNDLE_ID" data)" || fail "the app has no data container"
  python3 -I -B "$ROOT/tools/e2e/reset_check.py" "$container" \
    --mark "127.0.0.1:$port" \
    --mark "$(printf '%s' "$app_invite" | python3 -c 'import json,sys;print(json.load(sys.stdin)["tls_pin"])')" \
    || fail "the reset left data on the phone"
fi

# 11. A phone that starts again records and uploads: Location set to Always for real, a synthetic drive of about
#     18 minutes from the fixture route's start, and an invitation of its own. The app's own points are the only
#     ones after 2025 on this hub, so any day from 2026 on is the drive.
if [ "$expect_reset" = 1 ]; then
  after_invite="$("$hub_bin" --config "$HUB_CFG" invite)"
  xcrun simctl privacy "$udid" grant location-always "$BUNDLE_ID" || fail "could not allow Location"
  xcrun simctl location "$udid" start --speed=14 --interval=1 51.5000,-0.1400 51.6200,-0.0200 \
    || fail "could not play the route"
  after_log="$work/xcodebuild-after-reset.log"
  shots_args=()
  run_ui_tests "$after_log" TEST_RUNNER_TRACKEX_INVITE_AFTER_RESET="$after_invite" "${after_reset[@]}"
  xcrun simctl location "$udid" clear || true
  require_tests "$after_log"
  TOKEN="$(cat "$work/token")" HUB_URL="https://127.0.0.1:$port" python3 -I - <<'PY' || fail "the app's own recording did not reach the hub"
import json, os, ssl, sys, time, urllib.request
ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE

def get(path):
    req = urllib.request.Request(os.environ["HUB_URL"] + path, headers={"Authorization": "Bearer " + os.environ["TOKEN"]})
    return json.loads(urllib.request.urlopen(req, context=ctx, timeout=20).read())

for attempt in range(12):  # an upload the app handed to the system can land after the test
    on_route = set()  # timestamps across every day of this poll: a drive can span midnight
    for day in get("/v1/days?from=2026-01-01&to=9999-12-31")["days"]:
        points = get("/v1/days/" + day["date"])["points"]
        on_route.update(p["timestamp"] for p in points
                        if p["source"] == "phone" and 51.49 < p["lat"] < 51.63 and -0.15 < p["lon"] < -0.01)
    if len(on_route) >= 2:
        print("ui-test: hub holds", len(on_route), "points the app recorded")
        sys.exit(0)
    time.sleep(5)
sys.exit("ui-test: the hub holds no points of the route")
PY
fi
ok=1
