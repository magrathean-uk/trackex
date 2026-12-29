#!/usr/bin/env bash
# Direct install of the pilot and acceptance builds on G's iPhone and Apple
# Watch Ultra 2 (DEC-015); replaces TestFlight, which is not used.
#
# Usage:
#   tools/release/install-device.sh [--device <name|udid>] [--build-number <n>]
#   tools/release/install-device.sh --preflight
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
# Build counter: $TRACKEX_BUILDS_FILE, required: a file outside the repository
# with one `<build> <commit> <UTC time>` line per build. It has no default, so a
# wrong place cannot start the numbers again from 1 unnoticed. Blank lines and
# lines starting with # are skipped; any other line without exactly those three
# fields stops the run. A last line without its newline is ended before the new
# one is added.
# A build number is recorded once its build succeeds and is never reused.
# Build output goes under $CLEAN_DEV_BUILDS/trackex/device.
# Exit codes: 0 done, 1 failure, 2 usage, 3 a step needs G.
#
# --preflight (DEC-031) needs no device and makes no network call to Apple: it
# never signs, never installs and never records a build number. It prints one
# line per check (ok, FAIL, warn or skip) and, on FAIL, who acts (G or lead):
# xcodegen, xcodebuild, jq and `xcrun devicectl` present; Config/Release.env
# complete; a valid Apple Development identity whose certificate is for TEAM_ID
# (`security find-identity -v -p codesigning`, then the certificate's OU);
# Xcode lists the team (best effort: read-only read of Xcode's preferences,
# $TRACKEX_XCODE_PREFS, default ~/Library/Preferences/com.apple.dt.Xcode.plist);
# the working tree clean; at least $TRACKEX_PREFLIGHT_MIN_FREE_GB (default 10)
# GB free under $CLEAN_DEV_BUILDS; the build counter writable. When the tools,
# the config and the space pass, it runs the install's Release build with
# CODE_SIGNING_ALLOWED=NO (no -allowProvisioningUpdates) into the same derived
# data path, so the install build starts warm. Last line: `preflight: ready,
# connect the iPhone and the watch`, or what is missing and who fixes it.
# Preflight exit codes: 0 ready, 1 a lead problem, 2 usage, 3 only G's steps left.
set -euo pipefail

usage() { echo "usage: $0 [--device <name|udid>] [--build-number <n>] | --preflight" >&2; exit 2; }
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
. "$here/../../scripts/package-resolved-guard.sh"
. "$here/bundle-check.sh"
builds_file="${TRACKEX_BUILDS_FILE:-}"

# conf_value <KEY>: the value of KEY in Config/Release.env, empty when absent
# (the file is never sourced).
conf_value() { grep -E "^$1=" "$config" 2>/dev/null | head -n 1 | cut -d= -f2- || true; }

# conf <KEY>: the value of KEY in Config/Release.env, or stop.
conf() {
  local v
  v="$(conf_value "$1")"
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
       NF != 3 || $1 !~ /^[0-9]+$/ { bad = 1; exit }
       { if ($1 + 0 > max) max = $1 + 0 }
       END { if (bad) exit 1; print max + 0 }' "$builds_file"
}

# counter_writable: the build counter file can be written or created.
counter_writable() {
  local d
  if [ -e "$builds_file" ]; then
    [ -f "$builds_file" ] && [ -w "$builds_file" ]
    return
  fi
  d="$(dirname "$builds_file")"
  while [ ! -e "$d" ]; do d="$(dirname "$d")"; done
  [ -d "$d" ] && [ -w "$d" ] && [ -x "$d" ]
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

# wake_idle <json>: a paired iPhone or watch whose tunnel is idle
# ("disconnected" while it is wired or on the network) opens one on demand;
# ask it for its details so the next list shows it connected. Returns 0 when
# it woke at least one device. Failures are left to the checks that follow.
wake_idle() {
  local id woke=1
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    xcrun devicectl device info details --device "$id" --quiet >/dev/null 2>&1 && woke=0
  done < <(jq -r "$jq_fields"'
    .result.devices[]
    | select(physical and ((hw.platform // "") == "iOS" and (hw.deviceType // "") == "iPhone" or (hw.platform // "") == "watchOS"))
    | select((conn.state // conn.tunnelState // "") == "disconnected" and (conn.pairingState // "") == "paired")
    | .identifier' "$1")
  return $woke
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
  if ! connected "$state" && [ "$state" != disconnected ]; then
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
  if connected "$state" || { [ "$state" = disconnected ] && xcrun devicectl device info details --device "$watch_id" --quiet >/dev/null 2>&1; }; then
    watch_direct=1
  fi
  return 0
}

# signin_failure <log>: the build failed because Xcode has no account for the team.
signin_failure() {
  grep -qiE "No Accounts?:|No account for team|not signed in|Add a new account in (the )?Accounts|requires a development team|No signing certificate|Your session has expired|There are no accounts registered" "$1"
}

derived="${CLEAN_DEV_BUILDS:-}/trackex/xcode-device"

# One run at a time per build root: the build number is chosen, built, installed and recorded under a lock
# (a directory with the holder's process id), and the run that holds it is the only one using the shared derived
# data and the generated project. A lock whose process has gone is taken over.
install_lock="${CLEAN_DEV_BUILDS:-}/trackex/device/install.lock"

# in_lock_guard <sh text>: runs the text, with the lock as $1 and this run's process id as $2, while no other run can
# look at or change the lock. lockf holds the guard file only for that long and the system drops it when its holder
# dies, so it never goes stale. -k keeps the file: removing it would let two runs lock two different files.
in_lock_guard() {
  lockf -k -t 30 "$install_lock.guard" /bin/sh -c "$1" sh "$install_lock" "$$"
}

# Looking at the holder and taking its place are one step under the guard, so two runs cannot both take over a lock.
acquire_install_lock() {
  mkdir -p "$(dirname "$install_lock")" || fail "cannot create $(dirname "$install_lock")"
  local holder rc=0
  holder="$(in_lock_guard '
    holder="$(cat "$1/pid" 2>/dev/null)"
    if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null; then echo "$holder"; exit 3; fi
    mkdir -p "$1" && echo "$2" >"$1/pid"')" || rc=$?
  [ "$rc" -ne 3 ] \
    || fail "another install-device.sh run (process $holder) is using $CLEAN_DEV_BUILDS/trackex; wait for it to finish"
  [ "$rc" -eq 0 ] || fail "cannot take the install lock $install_lock"
  trap end_install EXIT
}

# Removes the lock only while it still names this run: a lock that another run has taken since is left alone.
release_install_lock() {
  in_lock_guard '[ "$(cat "$1/pid" 2>/dev/null)" != "$2" ] || { rm -f "$1/pid" && rmdir "$1"; }'
}

# The EXIT trap of the run that holds the lock. Package.resolved goes back before the lock does, so the next run
# cannot save the build's version as the original; a failed restore fails the run.
end_install() {
  local status=$?
  trackex_restore_package_resolved || [ "$status" -ne 0 ] || status=1
  release_install_lock || echo "warning: could not release the install lock $install_lock" >&2
  exit "$status"
}

# release_build <log> <team> <build> <commit> <extra xcodebuild arguments>...:
# the install's Release build of the iPhone app with its embedded Watch app. When Package.resolved could not be saved
# or put back, build_trouble says so, since the build itself is then not what failed. build_status is the build's own.
build_trouble="" build_status=0
release_build() {
  local blog="$1" team="$2" build="$3" commit="$4"
  shift 4
  local rc=0
  # The callers test this function's status, which switches off "set -e" in here, and show the log when it fails.
  trackex_guard_package_resolved >"$blog" 2>&1 || { build_trouble="could not save Package.resolved, so nothing was built"; return 1; }
  xcodebuild build \
    -project "$ROOT/Trackex.xcodeproj" -scheme Trackex -configuration Release \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$derived" \
    -clonedSourcePackagesDirPath "$CLEAN_DEV_BUILDS/trackex/xcode-packages" \
    "$@" -quiet \
    CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM="$team" \
    CURRENT_PROJECT_VERSION="$build" TRACKEX_COMMIT="$commit" >"$blog" 2>&1 || rc=$?
  build_status="$rc"
  if ! trackex_restore_package_resolved && [ "$rc" -eq 0 ]; then
    build_trouble="the build succeeded, but Package.resolved could not be put back"
    rc=1
  fi
  return "$rc"
}

# identity_for_team <team>: the keychain holds a valid Apple Development
# identity whose certificate is for the team (its OU; the name in brackets is
# the member ID, not the team). Read-only and local.
identity_for_team() {
  local ids hashes h
  ids="$(security find-identity -v -p codesigning 2>/dev/null)" || return 1
  hashes="$(printf '%s\n' "$ids" | awk '/"Apple Development: / { print toupper($2) }')"
  [ -n "$hashes" ] || return 1
  mkdir -p "$work/certs"
  security find-certificate -a -Z -c "Apple Development:" -p >"$work/certs.txt" 2>/dev/null || return 1
  awk -v dir="$work/certs" '
    /^SHA-1 hash: / { h = toupper($3); next }
    /-----BEGIN CERTIFICATE-----/ { f = dir "/" h ".pem" }
    f != "" { print > f }
    /-----END CERTIFICATE-----/ { if (f != "") close(f); f = "" }' "$work/certs.txt"
  for h in $hashes; do
    [ -f "$work/certs/$h.pem" ] || continue
    openssl x509 -noout -subject -nameopt sep_multiline -in "$work/certs/$h.pem" 2>/dev/null \
      | grep -E "^[[:space:]]*OU=$1\$" >/dev/null && return 0
  done
  return 1
}

# xcode_account <team>: prints ok, missing or unknown. Best effort: Xcode keeps
# its teams in its preferences under a key that has changed between releases.
xcode_account() {
  local prefs="${TRACKEX_XCODE_PREFS:-$HOME/Library/Preferences/com.apple.dt.Xcode.plist}" key xml
  [ -e "$prefs" ] || { echo missing; return; }
  if ! [ -r "$prefs" ] || ! plutil -lint -s "$prefs" >/dev/null 2>&1; then echo unknown; return; fi
  for key in IDEProvisioningTeamByIdentifier IDEProvisioningTeams; do
    xml="$(plutil -extract "$key" xml1 -o - "$prefs" 2>/dev/null)" || continue
    if grep -qF "<string>$1</string>" <<<"$xml"; then echo ok; return; fi
  done
  echo missing
}

# pf <ok|FAIL|warn|skip> <check> <detail>: one plain line per preflight check.
pf() { printf '%-4s %s: %s\n' "$1" "$2" "$3"; }
# pf_fail <lead|G> <check> <detail ending with what that person does>
pf_fail() {
  pf FAIL "$2" "$3"
  if [ "$1" = G ]; then g_missing+=("$2"); else lead_missing+=("$2"); fi
}

# preflight: every Mac-side check of the install, without a device; returns
# 0 ready, 1 a lead problem, 3 only G's steps left. Runs without set -e.
preflight() {
  lead_missing=()
  g_missing=()
  local tools_ok=1 cfg_ok=1 space_ok=1 team="" build=1 highest commit t k v
  local absent=() keys=()
  mkdir -p "$CLEAN_DEV_BUILDS/trackex/device" || fail "cannot create $CLEAN_DEV_BUILDS/trackex/device"
  work="$(mktemp -d "$CLEAN_DEV_BUILDS/trackex/device/preflight.XXXXXX")" || fail "cannot create a work directory"

  for t in xcodegen xcodebuild jq; do command -v "$t" >/dev/null 2>&1 || absent+=("$t"); done
  xcrun --find devicectl >/dev/null 2>&1 || absent+=("xcrun devicectl")
  if [ ${#absent[@]} -eq 0 ]; then
    pf ok tools "xcodegen, xcodebuild, jq and xcrun devicectl present"
  else
    tools_ok=0
    pf_fail lead tools "missing ${absent[*]}. lead: install them (xcodegen and jq from Homebrew; xcodebuild and devicectl come with Xcode)"
  fi

  if [ ! -f "$config" ]; then
    cfg_ok=0
    pf_fail lead config "Config/Release.env is missing. lead: restore it from main"
  else
    for k in TEAM_ID BUNDLE_ID WATCH_BUNDLE_ID WIDGET_BUNDLE_ID; do
      v="$(conf_value "$k")"
      [ -n "$v" ] || keys+=("$k")
    done
    team="$(conf_value TEAM_ID)"
    if [ -n "$team" ] && ! [[ "$team" =~ ^[A-Z0-9]{10}$ ]]; then
      keys+=("TEAM_ID (not a 10-character team ID: $team)")
      team=""
    fi
    if [ ${#keys[@]} -eq 0 ]; then
      pf ok config "Config/Release.env has TEAM_ID $team, BUNDLE_ID, WATCH_BUNDLE_ID and WIDGET_BUNDLE_ID"
    else
      cfg_ok=0
      pf_fail lead config "Config/Release.env lacks ${keys[*]}. lead: restore the values from main"
    fi
  fi

  if [ -z "$team" ]; then
    pf skip "signing identity" "needs TEAM_ID from Config/Release.env"
    pf skip "Xcode account" "needs TEAM_ID from Config/Release.env"
  else
    if identity_for_team "$team"; then
      pf ok "signing identity" "a valid Apple Development identity for team $team is in the keychain"
    else
      pf_fail G "signing identity" "no valid Apple Development identity for team $team in the keychain. G: in Xcode > Settings > Accounts select team $team, click Manage Certificates, then + > Apple Development"
    fi
    case "$(xcode_account "$team")" in
      ok) pf ok "Xcode account" "Xcode lists team $team (best effort, read from Xcode's preferences)" ;;
      missing) pf_fail G "Xcode account" "Xcode's preferences list no account for team $team (best effort). G: open Xcode > Settings > Accounts and sign in with the Apple Account of team $team" ;;
      *) pf warn "Xcode account" "Xcode's preferences could not be read, so the account for team $team is not checked (best effort); the install stops with a G step if it is missing" ;;
    esac
  fi

  local dirty n
  if ! dirty="$(git -C "$ROOT" status --porcelain --untracked-files=normal 2>&1)"; then
    pf_fail lead "working tree" "git status failed in $ROOT. lead: check the checkout"
  elif [ -n "$dirty" ]; then
    n="$(printf '%s\n' "$dirty" | grep -c .)"
    pf_fail lead "working tree" "dirty ($n paths, first: $(printf '%s\n' "$dirty" | head -n 1 | cut -c4-)). lead: commit or remove the changes"
  else
    pf ok "working tree" "clean"
  fi

  local min="${TRACKEX_PREFLIGHT_MIN_FREE_GB:-10}" free_kb free_gb
  [[ "$min" =~ ^[0-9]+$ ]] || fail "TRACKEX_PREFLIGHT_MIN_FREE_GB must be a whole number of GB: $min"
  free_kb="$(df -Pk "$CLEAN_DEV_BUILDS/trackex" 2>/dev/null | awk 'NR == 2 { print $4 }')"
  if ! [[ "$free_kb" =~ ^[0-9]+$ ]]; then
    space_ok=0
    pf_fail lead "build space" "cannot read the free space under $CLEAN_DEV_BUILDS. lead: check the volume"
  else
    free_gb=$((free_kb / 1024 / 1024))
    if [ "$free_gb" -lt "$min" ]; then
      space_ok=0
      pf_fail lead "build space" "$free_gb GB free under $CLEAN_DEV_BUILDS, below $min GB. lead: free space on that volume"
    else
      pf ok "build space" "$free_gb GB free under $CLEAN_DEV_BUILDS (at least $min GB)"
    fi
  fi

  if highest="$(highest_build)"; then
    build=$((highest + 1))
    if counter_writable; then
      pf ok "build counter" "$builds_file is writable; the install takes build $build"
    else
      pf_fail lead "build counter" "$builds_file cannot be written. lead: fix its permissions or its directory"
    fi
  else
    pf_fail lead "build counter" "could not read the earlier build numbers in $builds_file. lead: fix the lines that are not '<build> <commit> <UTC time>'"
  fi

  if [ "$tools_ok" = 1 ] && [ "$cfg_ok" = 1 ] && [ "$space_ok" = 1 ]; then
    local blog="$work/xcodebuild.log" app="$derived/Build/Products/Release-iphoneos/Trackex.app" msg after
    commit="$(git -C "$ROOT" rev-parse --verify 'HEAD^{commit}' 2>/dev/null)" || commit=none
    say "unsigned Release build for team $team, build $build, commit $commit"
    if ! (cd "$ROOT" && xcodegen generate --quiet) >"$work/xcodegen.log" 2>&1; then
      tail -n 20 "$work/xcodegen.log" >&2
      pf_fail lead "Release build" "xcodegen generate failed; log: $work/xcodegen.log. lead: fix project.yml"
    elif release_build "$blog" "$team" "$build" "$commit" CODE_SIGNING_ALLOWED=NO; [ -n "$build_trouble" ]; then
      tail -n 30 "$blog" >&2
      pf_fail lead "Release build" "$build_trouble. lead: check the disk and Package.resolved, then run --preflight again"
    elif [ "$build_status" -ne 0 ]; then
      tail -n 30 "$blog" >&2
      pf_fail lead "Release build" "xcodebuild failed; full log: $blog. lead: fix the build, then run --preflight again"
    elif ! msg="$( (check_products "$app" "$(conf_value BUNDLE_ID)" "$(conf_value WATCH_BUNDLE_ID)" \
      "$(conf_value WIDGET_BUNDLE_ID)" "$build" "$commit") 2>&1)"; then
      pf_fail lead "Release build" "the built app is wrong: ${msg#FAIL: }. lead: fix project.yml"
    elif after="$(git -C "$ROOT" status --porcelain --untracked-files=normal 2>&1)" && [ -n "$after" ] && [ -z "$dirty" ]; then
      pf_fail lead "Release build" "the build left the working tree dirty (first: $(printf '%s\n' "$after" | head -n 1 | cut -c4-)). lead: ignore or stop tracking the generated files"
    else
      pf ok "Release build" "unsigned Release build for generic iOS succeeded; derived data warm in $derived"
    fi
  else
    pf skip "Release build" "not run until the tools, Config/Release.env and the build space pass"
  fi

  if [ ${#lead_missing[@]} -eq 0 ] && [ ${#g_missing[@]} -eq 0 ]; then
    echo "preflight: ready, connect the iPhone and the watch"
    return 0
  fi
  local line="preflight: not ready;"
  [ ${#lead_missing[@]} -eq 0 ] || line="$line lead to fix: $(join_list "${lead_missing[@]}");"
  [ ${#g_missing[@]} -eq 0 ] || line="$line G to fix: $(join_list "${g_missing[@]}");"
  echo "$line see the FAIL lines above"
  [ ${#lead_missing[@]} -eq 0 ] && return 3
  return 1
}

# join_list <item>...: the items joined with ", ".
join_list() {
  local out="$1"
  shift
  local i
  for i in "$@"; do out="$out, $i"; done
  printf '%s' "$out"
}

main() {
  device_arg=""
  local requested="" preflight_mode=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --device) [ $# -ge 2 ] && [ -n "$2" ] || usage; device_arg="$2"; shift 2 ;;
      --build-number) [ $# -ge 2 ] || usage; requested="$2"; shift 2 ;;
      --preflight) preflight_mode=1; shift ;;
      *) usage ;;
    esac
  done
  if [ "$preflight_mode" = 1 ] && { [ -n "$device_arg" ] || [ -n "$requested" ]; }; then usage; fi
  if [ -n "$requested" ] && ! [[ "$requested" =~ ^[1-9][0-9]*$ ]]; then
    fail "build number must be a positive integer: $requested"
  fi
  [ -n "${CLEAN_DEV_BUILDS:-}" ] || fail "CLEAN_DEV_BUILDS is not set; build output goes under \$CLEAN_DEV_BUILDS/trackex"
  [ -n "$builds_file" ] || fail "TRACKEX_BUILDS_FILE is not set; name the file, outside the repository, that lists every earlier build"
  acquire_install_lock
  if [ "$preflight_mode" = 1 ]; then
    local rc=0
    preflight || rc=$?
    exit "$rc"
  fi

  require_clean_tree
  local commit bundle watch_bundle widget_bundle team highest build
  commit="$(git -C "$ROOT" rev-parse --verify 'HEAD^{commit}')" || fail "no HEAD commit"
  bundle="$(conf BUNDLE_ID)"
  watch_bundle="$(conf WATCH_BUNDLE_ID)"
  widget_bundle="$(conf WIDGET_BUNDLE_ID)"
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
  if wake_idle "$list"; then
    xcrun devicectl list devices --json-output "$list" --quiet >/dev/null 2>"$work/devicectl.err" \
      || fail "xcrun devicectl list devices failed: $(cat "$work/devicectl.err")"
  fi
  check_phone "$list"
  check_watch "$list"
  say "iPhone '$phone_name' ($phone_id); watch '$watch_name' ($watch_id, $([ "$watch_direct" = 1 ] && echo direct || echo through the phone))"
  say "build $build (highest earlier $highest), commit $commit"

  local blog="$work/xcodebuild.log"
  (cd "$ROOT" && xcodegen generate --quiet) || fail "xcodegen generate failed"
  say "building for team $team"
  if ! release_build "$blog" "$team" "$build" "$commit" -allowProvisioningUpdates; then
    tail -n 30 "$blog" >&2
    if signin_failure "$blog"; then
      g_step "Xcode is not signed in to the team $team, so it cannot sign the apps." \
        "Open Xcode > Settings > Accounts and sign in with the Apple Account that belongs to team $team." \
        "Select the team there and click Download Manual Profiles if it offers it."
    fi
    fail "${build_trouble:-xcodebuild build failed}; full log: $blog"
  fi
  require_clean_tree

  local app="$derived/Build/Products/Release-iphoneos/Trackex.app"
  check_products "$app" "$bundle" "$watch_bundle" "$widget_bundle" "$build" "$commit"
  codesign -dvv "$app" 2>&1 | grep "^TeamIdentifier=$team\$" >/dev/null \
    || fail "the built app is not signed by team $team"

  # The number is used from here on, whatever happens to the install.
  mkdir -p "$(dirname "$builds_file")"
  # A last line without its newline would take the new record onto its own, and the new number would be chosen again.
  if [ -s "$builds_file" ] && [ -n "$(tail -c 1 "$builds_file")" ]; then
    printf '\n' >>"$builds_file"
  fi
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
      if grep -qE '(^|[^0-9])(12040|12018)([^0-9]|$)' "$work/install-watch.log"; then
        say "waking the watch and retrying the install"
        xcrun devicectl device info details --device "$watch_id" --quiet >/dev/null 2>&1 || true
        sleep 20
        if ! xcrun devicectl device install app --device "$watch_id" "$app/Watch/TrackexWatch.app" --quiet \
          >"$work/install-watch-retry.log" 2>&1; then
          cat "$work/install-watch-retry.log" >&2
          g_step "installing on the watch '$watch_name' failed after a retry." "Unlock and wake the watch, keep it near the iPhone, then try again."
        fi
      else
        fail "installing on the watch '$watch_name' failed; unlock it, keep it near the iPhone and run again"
      fi
    }
  else
    say "the watch '$watch_name' gets the Watch app through the iPhone; if Trackex does not appear on it, open Watch on the iPhone and tap Install next to Trackex"
  fi

  echo "build: $build commit: $commit"
}

main "$@"
