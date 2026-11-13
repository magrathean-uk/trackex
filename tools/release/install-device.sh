#!/usr/bin/env bash
# Direct install of the pilot and acceptance builds on G's iPhone and Apple
# Watch Ultra 2 (DEC-015); replaces TestFlight, which is not used.
#
# Usage:
#   tools/release/install-device.sh [--device <name|udid>] [--build-number <n>]
#
# Refuses a dirty tree, checks the iPhone and the watch before building, stamps
# TRACKEX_COMMIT (HEAD) and a build number above every earlier one, builds the
# iPhone app with its embedded Watch app signed for the team in
# Config/Release.env (automatic signing, -allowProvisioningUpdates), installs it
# on the iPhone with `xcrun devicectl` and on the paired watch, and prints
# `build: <n> commit: <sha>`.
#
# iPhone: --device names it (name, UDID, CoreDevice identifier, serial number or
# ECID); without it, the one physical iPhone devicectl lists.
# Watch: the physical watchOS device devicectl lists. When it is connected the
# Watch app is also installed on it directly as a second device; when it is
# listed and paired but not connected, it gets the Watch app through the phone
# (the iPhone app embeds it). A watch devicectl does not list, or lists as not
# paired, stops the run before the build.
#
# Build counter: $TRACKEX_BUILDS_FILE, default ~/dev/machine/records/trackex/builds.txt
# (outside the repository), one `<build> <commit> <UTC time>` line per build.
# A build number is recorded once its build succeeds and is never reused.
# Build output goes under $CLEAN_DEV_BUILDS/trackex/device.
# Exit codes: 0 done, 1 failure, 2 usage, 3 a step needs G.
set -euo pipefail

usage() { echo "usage: $0 [--device <name|udid>] [--build-number <n>]" >&2; exit 2; }
fail() { echo "FAIL: $*" >&2; exit 1; }
say() { echo "==> $*" >&2; }
# g_step <what is wrong> <step>...: says what is wrong and what G does, exit 3.
g_step() {
  local what="$1" i=1
  shift
  echo "G STEP: $what" >&2
  for s in "$@"; do echo "  $i. $s" >&2; i=$((i + 1)); done
  echo "  $i. Then run: tools/release/install-device.sh${device_arg:+ --device \"$device_arg\"}" >&2
  exit 3
}

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${TRACKEX_ROOT:-$(git -C "$here" rev-parse --show-toplevel)}"
config="$ROOT/Config/Release.env"
builds_file="${TRACKEX_BUILDS_FILE:-$HOME/dev/machine/records/trackex/builds.txt}"

# conf <KEY>: the value of KEY in Config/Release.env (the file is never sourced).
conf() {
  local v
  v="$(grep -E "^$1=" "$config" | head -n 1 | cut -d= -f2-)" || true
  [ -n "$v" ] || fail "$1 is missing from Config/Release.env"
  printf '%s' "$v"
}

require_clean_tree() {
  local dirty
  dirty="$(git -C "$ROOT" status --porcelain --untracked-files=normal)" \
    || fail "git status failed in $ROOT"
  if [ -n "$dirty" ]; then
    echo "$dirty" >&2
    fail "working tree is dirty; commit or remove the changes above first"
  fi
}

# highest_build: the highest build number in the counter file, 0 when it is empty or absent.
highest_build() {
  [ -f "$builds_file" ] || { echo 0; return; }
  awk '/^[[:space:]]*(#|$)/ { next }
       $1 !~ /^[0-9]+$/ { bad = 1; exit }
       { if ($1 + 0 > max) max = $1 + 0 }
       END { if (bad) exit 1; print max + 0 }' "$builds_file"
}

# plist_value <file> <key>
plist_value() { plutil -extract "$2" raw -o - "$1" 2>/dev/null || true; }

# check_bundle <app dir> <bundle id> <build> <commit>: the bundle carries this identity.
check_bundle() {
  local info="$1/Info.plist" got
  [ -f "$info" ] || fail "missing $info"
  got="$(plist_value "$info" CFBundleIdentifier)"
  [ "$got" = "$2" ] || fail "$1: bundle ID is '$got', expected '$2'"
  got="$(plist_value "$info" CFBundleVersion)"
  [ "$got" = "$3" ] || fail "$1: build number is '$got', expected '$3'"
  got="$(plist_value "$info" TrackexCommit)"
  [ "$got" = "$4" ] || fail "$1: TrackexCommit is '$got', expected '$4'"
}

# Device fields, read from the `properties` dictionary with the deprecated
# top-level keys as fallback, so older and newer devicectl output both work.
# shellcheck disable=SC2016 # jq program, not shell expansion
jq_fields='def hw: ((.hardwareProperties // {}) + (.properties.hardware // {}));
  def conn: ((.connectionProperties // {}) + (.properties.connection // {}));
  def st: ((.deviceProperties // {}) + (.properties.state // {}));
  def devmode: (st.developerModeStatus // .deviceProperties.developerModeStatus) as $d
    | if ($d | type) == "object" then ($d | keys | first // "unknown")
      elif ($d | type) == "string" then $d else "unknown" end;
  def row: [ (st.name // ""), (hw.udid // .identifier), (.identifier // ""),
    (conn.state // conn.tunnelState // "unknown"), (conn.pairingState // "unknown"), devmode ] | @tsv;
  def physical: (hw.reality // "") == "physical";'

# devices_of <json> <platform> <device type or empty> <selector or empty>:
# tab-separated rows (name, id, CoreDevice id, connection, pairing, Developer
# Mode) of the physical devices that match.
devices_of() {
  jq -r --arg p "$2" --arg t "$3" --arg sel "$4" "$jq_fields"'
    .result.devices[]
    | select(physical and ((hw.platform // "") == $p) and ($t == "" or (hw.deviceType // "") == $t))
    | select($sel == "" or ([st.name, hw.udid, .identifier, hw.serialNumber, (hw.ecid // empty | tostring)]
        | map(select(. != null) | ascii_downcase) | index($sel | ascii_downcase)) != null)
    | row' "$1"
}

# connected <state>: devicectl reports a usable connection.
connected() { case "$1" in connected | available) return 0 ;; *) return 1 ;; esac; }

phone_steps_connect=(
  "Connect the iPhone to this Mac with a cable (or keep it on the same Wi-Fi with the screen on) and unlock it."
  "If the iPhone asks whether to trust this computer, tap Trust and enter the passcode."
  "In Xcode, open Window > Devices and Simulators and wait until the iPhone shows as connected."
)

# check_phone <json>: sets phone_id and phone_name, or stops with the G step.
check_phone() {
  local rows n
  # Only iPhones: an iPad is also an iOS device.
  rows="$(devices_of "$1" iOS iPhone "$device_arg")" || fail "cannot read the devicectl device list"
  n="$(printf '%s' "$rows" | grep -c . || true)"
  if [ "$n" -eq 0 ]; then
    if [ -n "$device_arg" ]; then
      g_step "the iPhone is not connected: devicectl lists no iPhone named '$device_arg'." \
        "${phone_steps_connect[@]}" "Check the name with: xcrun devicectl list devices"
    fi
    g_step "the iPhone is not connected: devicectl lists no physical iPhone." "${phone_steps_connect[@]}"
  fi
  if [ "$n" -gt 1 ]; then
    echo "$rows" | cut -f1,2 | sed 's/^/  /' >&2
    fail "devicectl lists more than one iPhone (above); choose one with --device <name|udid>"
  fi
  local state pairing devmode
  IFS=$'\t' read -r phone_name phone_id _ state pairing devmode <<<"$rows"
  if [ "$pairing" != paired ]; then
    g_step "the iPhone '$phone_name' is not paired with this Mac (pairing state: $pairing)." \
      "Connect the iPhone with a cable and unlock it." \
      "Tap Trust on the iPhone when it asks about this computer and enter the passcode."
  fi
  if [ "$devmode" = disabled ]; then
    g_step "Developer Mode is off on the iPhone '$phone_name'." \
      "On the iPhone open Settings > Privacy & Security > Developer Mode and turn it on." \
      "Let the iPhone restart, unlock it and confirm Turn On."
  fi
  if ! connected "$state"; then
    g_step "the iPhone '$phone_name' is not connected (devicectl state: $state)." "${phone_steps_connect[@]}"
  fi
  local lock="$work/lock.json" locked
  if ! xcrun devicectl device info lockState --device "$phone_id" --json-output "$lock" --quiet >/dev/null 2>&1; then
    g_step "the iPhone '$phone_name' did not answer; it is locked or not reachable." "${phone_steps_connect[@]}"
  fi
  locked="$(jq -r '.result.passcodeRequired // false' "$lock")"
  if [ "$locked" = true ]; then
    g_step "the iPhone '$phone_name' is locked." "Unlock the iPhone and keep the screen on until the install finishes."
  fi
}

watch_steps=(
  "On the iPhone open the Watch app and check that the Ultra 2 is paired with it."
  "On the watch open Settings > Privacy & Security > Developer Mode and turn it on (restart and confirm)."
  "Keep the watch unlocked, near the iPhone and off the charger screen."
  "In Xcode, open Window > Devices and Simulators with the iPhone connected and wait until the watch is listed."
)

# check_watch <json>: sets watch_id, watch_name and watch_direct (1 when it is connected), or stops.
check_watch() {
  local rows n state pairing devmode
  rows="$(devices_of "$1" watchOS "" "")" || fail "cannot read the devicectl device list"
  n="$(printf '%s' "$rows" | grep -c . || true)"
  [ "$n" -gt 0 ] || g_step "the Apple Watch is not paired or not reachable: devicectl lists no watch." "${watch_steps[@]}"
  if [ "$n" -gt 1 ]; then
    # Prefer the one that is connected; otherwise the choice is ambiguous.
    local live
    live="$(printf '%s\n' "$rows" | awk -F'\t' '$4 == "connected" || $4 == "available"')"
    [ "$(printf '%s' "$live" | grep -c . || true)" -eq 1 ] \
      || fail "devicectl lists more than one Apple Watch and not exactly one is connected; unpair the old one in Xcode's Devices window"
    rows="$live"
  fi
  IFS=$'\t' read -r watch_name watch_id _ state pairing devmode <<<"$rows"
  if [ "$pairing" != paired ]; then
    g_step "the Apple Watch '$watch_name' is not paired (pairing state: $pairing)." "${watch_steps[@]}"
  fi
  if [ "$devmode" = disabled ]; then
    g_step "Developer Mode is off on the Apple Watch '$watch_name'." \
      "On the watch open Settings > Privacy & Security > Developer Mode and turn it on." \
      "Let the watch restart, unlock it and confirm Turn On."
  fi
  watch_direct=0
  connected "$state" && watch_direct=1
  return 0
}

# signin_failure <log>: the build failed because Xcode has no account for the team.
signin_failure() {
  grep -qiE "No Accounts?:|No account for team|not signed in|Add a new account in (the )?Accounts|requires a development team|No signing certificate|Your session has expired|There are no accounts registered" "$1"
}

main() {
  device_arg=""
  local requested=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --device) [ $# -ge 2 ] && [ -n "$2" ] || usage; device_arg="$2"; shift 2 ;;
      --build-number) [ $# -ge 2 ] || usage; requested="$2"; shift 2 ;;
      *) usage ;;
    esac
  done
  if [ -n "$requested" ] && ! [[ "$requested" =~ ^[1-9][0-9]*$ ]]; then
    fail "build number must be a positive integer: $requested"
  fi
  [ -n "${CLEAN_DEV_BUILDS:-}" ] || fail "CLEAN_DEV_BUILDS is not set; build output goes under \$CLEAN_DEV_BUILDS/trackex"

  require_clean_tree
  local commit bundle watch_bundle team highest build
  commit="$(git -C "$ROOT" rev-parse --verify 'HEAD^{commit}')" || fail "no HEAD commit"
  bundle="$(conf BUNDLE_ID)"
  watch_bundle="$(conf WATCH_BUNDLE_ID)"
  team="$(conf TEAM_ID)"

  highest="$(highest_build)" || fail "could not read the earlier build numbers in $builds_file"
  if [ -n "$requested" ]; then
    [ "$requested" -gt "$highest" ] \
      || fail "build number $requested is not above the highest earlier build $highest ($builds_file)"
    build="$requested"
  else
    build=$((highest + 1))
  fi

  mkdir -p "$CLEAN_DEV_BUILDS/trackex/device"
  work="$(mktemp -d "$CLEAN_DEV_BUILDS/trackex/device/$build.XXXXXX")"

  # Both devices are checked before the build, so a missing one costs nothing.
  local list="$work/devices.json"
  xcrun devicectl list devices --json-output "$list" --quiet >/dev/null 2>"$work/devicectl.err" \
    || fail "xcrun devicectl list devices failed: $(cat "$work/devicectl.err")"
  check_phone "$list"
  check_watch "$list"
  say "iPhone '$phone_name' ($phone_id); watch '$watch_name' ($watch_id, $([ "$watch_direct" = 1 ] && echo direct || echo through the phone))"
  say "build $build (highest earlier $highest), commit $commit"

  local derived="$CLEAN_DEV_BUILDS/trackex/xcode-device" blog="$work/xcodebuild.log"
  (cd "$ROOT" && xcodegen generate --quiet) || fail "xcodegen generate failed"
  say "building for team $team"
  if ! xcodebuild build \
    -project "$ROOT/Trackex.xcodeproj" -scheme Trackex -configuration Release \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$derived" \
    -clonedSourcePackagesDirPath "$CLEAN_DEV_BUILDS/trackex/xcode-packages" \
    -allowProvisioningUpdates -quiet \
    CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM="$team" \
    CURRENT_PROJECT_VERSION="$build" TRACKEX_COMMIT="$commit" >"$blog" 2>&1; then
    tail -n 30 "$blog" >&2
    if signin_failure "$blog"; then
      g_step "Xcode is not signed in to the team $team, so it cannot sign the apps." \
        "Open Xcode > Settings > Accounts and sign in with the Apple Account that belongs to team $team." \
        "Select the team there and click Download Manual Profiles if it offers it."
    fi
    fail "xcodebuild build failed; full log: $blog"
  fi
  require_clean_tree

  local app="$derived/Build/Products/Release-iphoneos/Trackex.app"
  check_bundle "$app" "$bundle" "$build" "$commit"
  check_bundle "$app/Watch/TrackexWatch.app" "$watch_bundle" "$build" "$commit"
  codesign -dvv "$app" 2>&1 | grep -q "^TeamIdentifier=$team\$" \
    || fail "the built app is not signed by team $team"

  # The number is used from here on, whatever happens to the install.
  mkdir -p "$(dirname "$builds_file")"
  printf '%s %s %s\n' "$build" "$commit" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$builds_file"

  say "installing on the iPhone '$phone_name'"
  xcrun devicectl device install app --device "$phone_id" "$app" --quiet >"$work/install-phone.log" 2>&1 || {
    cat "$work/install-phone.log" >&2
    fail "installing on the iPhone '$phone_name' failed; unlock it, keep it connected and run again"
  }
  if [ "$watch_direct" = 1 ]; then
    say "installing on the watch '$watch_name'"
    xcrun devicectl device install app --device "$watch_id" "$app/Watch/TrackexWatch.app" --quiet \
      >"$work/install-watch.log" 2>&1 || {
      cat "$work/install-watch.log" >&2
      fail "installing on the watch '$watch_name' failed; unlock it, keep it near the iPhone and run again"
    }
  else
    say "the watch '$watch_name' gets the Watch app through the iPhone; if Trackex does not appear on it, open Watch on the iPhone and tap Install next to Trackex"
  fi

  echo "build: $build commit: $commit"
}

main "$@"
