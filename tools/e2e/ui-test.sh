#!/usr/bin/env bash
# UI tests of the iPhone app against a scratch hub on loopback.
#   tools/e2e/ui-test.sh
# Builds trackex-hub and the app with its UI test bundle under $CLEAN_DEV_BUILDS/trackex, starts a scratch hub,
# loads six fixture days into it through the hub API, pairs a dedicated simulator by pasting the hub's
# invitation in the test, and runs AppUITests: the map shows routes, each period filter changes the visible
# day count, the speed switch shows the legend, a tapped route opens its day and delete-this-day removes it.
# Afterwards it asks the hub whether that day is gone. The scratch directory is kept on failure; the
# simulator it booted is shut down on exit. TRACKEX_UI_SIM_NAME names the simulator (default trackex-ui-test).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
[ "$#" -eq 0 ] || { echo "usage: tools/e2e/ui-test.sh" >&2; exit 2; }
if [ -z "${CLEAN_DEV_BUILDS:-}" ]; then
  echo "error: CLEAN_DEV_BUILDS is not set; build output must go under \$CLEAN_DEV_BUILDS/trackex" >&2
  exit 2
fi
BUILD="$CLEAN_DEV_BUILDS/trackex"
mkdir -p "$BUILD/e2e"
BUNDLE_ID="com.magrathean.trackex"
SIM_NAME="${TRACKEX_UI_SIM_NAME:-trackex-ui-test}"
fail() { echo "ui-test: FAIL: $*" >&2; exit 1; }

work="$(mktemp -d "$BUILD/e2e/ui.XXXXXX")"
hub_pid=""
udid=""
ok=0
cleanup() {
  [ -z "$hub_pid" ] || { kill "$hub_pid" 2>/dev/null || true; wait "$hub_pid" 2>/dev/null || true; }
  [ -z "$udid" ] || xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
  if [ "$ok" = 1 ]; then rm -rf "$work"; else echo "ui-test: failed; scratch kept at $work" >&2; fi
}
trap cleanup EXIT

# 1. Hub binary.
hub_bin="${TRACKEX_HUB_BIN:-}"
if [ -z "$hub_bin" ]; then
  CARGO_TARGET_DIR="$BUILD/hub-target" cargo build --quiet --manifest-path "$ROOT/hub/Cargo.toml" --bin trackex-hub
  hub_bin="$BUILD/hub-target/debug/trackex-hub"
fi

# 2. Simulator: a dedicated device, erased so the Keychain and defaults start empty.
if [ -n "${TRACKEX_UI_UDID:-}" ]; then
  udid="$TRACKEX_UI_UDID"
else
  udid="$(xcrun simctl list devices available | grep -F "    $SIM_NAME (" | head -n 1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/' || true)"
  if [ -z "$udid" ]; then
    runtime="$(xcrun simctl list runtimes available -j | python3 -c 'import json,sys
r=[x["identifier"] for x in json.load(sys.stdin)["runtimes"] if x["identifier"].split(".")[-1].startswith("iOS-") and "iPhone19" not in x["identifier"]]
print(sorted(r)[-1] if r else "")')"
    [ -n "$runtime" ] || fail "no iOS simulator runtime is installed"
    udid="$(xcrun simctl create "$SIM_NAME" "iPhone 17" "$runtime")" || fail "could not create simulator $SIM_NAME"
  fi
fi
xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
xcrun simctl erase "$udid"
xcrun simctl boot "$udid"
xcrun simctl bootstatus "$udid" -b >/dev/null

# 3. Build the app and the UI test bundle.
(cd "$ROOT" && xcodegen generate --quiet)
build_log="$work/xcodebuild-build.log"
(cd "$ROOT" && xcodebuild build-for-testing \
  -project Trackex.xcodeproj -scheme Trackex -destination "id=$udid" \
  -derivedDataPath "$BUILD/xcode" -clonedSourcePackagesDirPath "$BUILD/xcode-packages" \
  -only-testing:TrackexAppUITests -quiet) >"$build_log" 2>&1 \
  || { tail -n 40 "$build_log" >&2; fail "xcodebuild build-for-testing"; }

# 4. Scratch hub.
port="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
mkdir -p "$work/hub/data"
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

# 5. Fixture days through the hub API: one in 2024 and five in 2025 (three in June, latest 2025-06-16).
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

# 6. Pair the app: a second, single-use invitation that the test pastes in.
app_invite="$("$hub_bin" --config "$HUB_CFG" invite)"
printf '%s' "$app_invite" | python3 -c 'import json,sys;json.load(sys.stdin)' || fail "unexpected invite output"

# 7. Motion is granted up front; the test answers the other system alerts. Then the tests.
xcrun simctl privacy "$udid" grant motion "$BUNDLE_ID" || true
test_log="$work/xcodebuild-test.log"
set +e
(cd "$ROOT" && TEST_RUNNER_TRACKEX_INVITE="$app_invite" xcodebuild test-without-building \
  -project Trackex.xcodeproj -scheme Trackex -destination "id=$udid" \
  -derivedDataPath "$BUILD/xcode" -only-testing:TrackexAppUITests) >"$test_log" 2>&1
status=$?
set -e
if [ "$status" -ne 0 ]; then
  grep -E "error:|failed|Test Case" "$test_log" | tail -n 30 >&2 || tail -n 30 "$test_log" >&2
  fail "AppUITests (log $test_log)"
fi
grep -E "Test Case .* (passed|failed)" "$test_log" | tail -n 5

# 8. The hub confirms the deleted day.
TOKEN="$(cat "$work/token")" HUB_URL="$(printf '%s' "$app_invite" | python3 -c 'import json,sys;print(json.load(sys.stdin)["hub_url"])')" python3 -I - <<'PY' || fail "hub still holds the deleted day"
import json, os, ssl, urllib.request
ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
req = urllib.request.Request(os.environ["HUB_URL"] + "/v1/days?from=2024-01-01&to=2025-12-31",
                             headers={"Authorization": "Bearer " + os.environ["TOKEN"]})
days = [d["date"] for d in json.loads(urllib.request.urlopen(req, context=ctx, timeout=20).read())["days"]]
assert "2025-06-16" not in days and len(days) == 5, days
print("ui-test: hub holds", len(days), "days; 2025-06-16 is gone")
PY
ok=1
echo "ui-test: pass"
