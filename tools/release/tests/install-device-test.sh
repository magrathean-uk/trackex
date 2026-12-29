#!/usr/bin/env bash
# Tests for tools/release/install-device.sh with stubbed xcrun devicectl,
# xcodegen, xcodebuild and codesign in a throwaway repository and a throwaway
# build counter. Covers the install path, a dirty tree, a lower build number, a
# missing or unready iPhone, a missing watch and Xcode without the team account,
# and --preflight (stubbed `security`, Xcode preferences in a throwaway plist):
# ready, missing identity, dirty tree, build failure and the other checks.
# Run by tools/release/tests/run.sh.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../install-device.sh"
src="$(cd "$here/../../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/install-device-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/bin"
cp "$here/xcrun-stub" "$work/bin/xcrun"
for tool in xcodegen xcodebuild codesign security; do
  cp "$here/$tool-stub" "$work/bin/$tool"
done
# openssl prints the subject, then far more than a pipe holds, as the codesign stub does: the OU check must
# read to the end instead of stopping at its match (SIGPIPE under pipefail).
real_openssl="$(command -v openssl)"
cat >"$work/bin/openssl" <<EOF
#!/bin/sh
"$real_openssl" "\$@" || exit \$?
case "\$*" in
  *-subject*) i=0; while [ "\$i" -lt 4000 ]; do echo "padding line \$i after the subject, well past the pipe buffer"; i=\$((i + 1)); done ;;
esac
EOF
printf '#!/bin/sh\nprintf "sleep %%s\\n" "$*" >> "$STUB_LOG"\n' >"$work/bin/sleep"
chmod +x "$work/bin/"*
# The script must reach Apple only through these stubs.
for tool in asc op-cached; do
  printf '#!/bin/sh\necho "%s must not be called" >&2\nexit 9\n' "$tool" >"$work/bin/$tool"
  chmod +x "$work/bin/$tool"
done

# Apple Development certificates for the security stub: one for the team, one
# for another team. The name in brackets is a member ID, not the team.
mkdir -p "$work/certs"
for c in team:NPSQV9WYS5 other:ZZZZZZZZZZ; do
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
    -keyout "$work/certs/${c%%:*}.key" -out "$work/certs/${c%%:*}.pem" \
    -subj "/UID=ABCDE12345/CN=Apple Development: Test Person (ABCDE12345)/OU=${c#*:}/O=Test Person/C=GB" \
    >/dev/null 2>&1 || { echo "FAIL cannot make the test certificate"; exit 1; }
done

# Xcode preferences: one lists the team, one lists another team only.
xcode_prefs() { # xcode_prefs <file> <team id>
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>IDEProvisioningTeamByIdentifier</key><dict><key>ACCOUNT-1</key><array><dict><key>teamID</key><string>%s</string><key>teamName</key><string>Test</string></dict></array></dict></dict></plist>\n' "$2" >"$1"
}
xcode_prefs "$work/xcode-team.plist" NPSQV9WYS5
xcode_prefs "$work/xcode-other.plist" ZZZZZZZZZZ
printf 'not a plist' >"$work/xcode-garbage.plist"

repo="$work/repo"
git init -q -b main "$repo"
mkdir -p "$repo/Config"
cp "$src/Config/Release.env" "$repo/Config/Release.env"
git -C "$repo" add -A
git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -q -m fixture
sha="$(git -C "$repo" rev-parse HEAD)"

counter="$work/records/builds.txt"
seed_counter() {
  mkdir -p "$(dirname "$counter")"
  printf '# build commit utc\n3 aaa 2026-01-01T00:00:00Z\n12 bbb 2026-01-02T00:00:00Z\n7 ccc 2026-01-03T00:00:00Z\n' >"$counter"
}

passed=0
failed=0
out="$work/out"
log="$work/log"
pass() { passed=$((passed + 1)); echo "PASS $1"; }
flunk() { failed=$((failed + 1)); echo "FAIL $1"; }

# run_case <name> <expected exit> <expected output fragment> [VAR=value ...] -- <args>
run_case() {
  local name="$1" want_rc="$2" want_text="$3" rc
  shift 3
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ $# -gt 0 ] && shift
  : >"$log"
  (
    cd "$repo" || exit 99
    export PATH="$work/bin:$PATH" STUB_LOG="$log" STUB_WORK="$work" TRACKEX_ROOT="$repo" \
      CLEAN_DEV_BUILDS="$work/builds" TRACKEX_BUILDS_FILE="$counter" \
      TRACKEX_XCODE_PREFS="$work/xcode-team.plist" TRACKEX_PREFLIGHT_MIN_FREE_GB=0
    for e in "${envs[@]+"${envs[@]}"}"; do export "${e?}"; done
    [ -n "${TRACKEX_BUILDS_FILE:-}" ] || unset TRACKEX_BUILDS_FILE
    "$script" "$@"
  ) >"$out" 2>&1
  rc=$?
  if [ "$rc" -eq "$want_rc" ] && grep -qF -- "$want_text" "$out"; then
    pass "$name"
  else
    flunk "$name: exit $rc (want $want_rc), output lacks '$want_text':"
    sed 's/^/    /' "$out"
  fi
}

logged() {
  if grep -qF -- "$2" "$log"; then pass "$1"; else flunk "$1: call log lacks '$2':"; sed 's/^/    /' "$log"; fi
}
not_logged() {
  if grep -qF -- "$2" "$log"; then flunk "$1: call log has '$2':"; sed 's/^/    /' "$log"; else pass "$1"; fi
}
said() {
  if grep -qF -- "$2" "$out"; then pass "$1"; else flunk "$1: output lacks '$2':"; sed 's/^/    /' "$out"; fi
}
counter_last() { # counter_last <name> <expected first field of the last line>
  local got
  got="$(tail -n 1 "$counter" 2>/dev/null | cut -d' ' -f1)"
  if [ "$got" = "$2" ]; then pass "$1"; else flunk "$1: last counter entry is '$got', want '$2'"; fi
}

# Install: earlier builds 3, 12 and 7, so the next build is 13.
seed_counter
run_case "install stamps and prints the build identity" 0 "build: 13 commit: $sha" --
logged "build number above every earlier one" "CURRENT_PROJECT_VERSION=13"
logged "commit stamped as TRACKEX_COMMIT" "TRACKEX_COMMIT=$sha"
logged "signed for the team" "DEVELOPMENT_TEAM=NPSQV9WYS5"
logged "automatic signing" "CODE_SIGN_STYLE=Automatic"
logged "provisioning updates allowed" "-allowProvisioningUpdates"
logged "built for devices" "-destination generic/platform=iOS "
logged "installs on the physical iPhone" "devicectl device install app --device PHONE-UDID $work/builds/trackex/xcode-device/Build/Products/Release-iphoneos/Trackex.app"
logged "installs on the connected watch directly" "devicectl device install app --device WATCH-UDID $work/builds/trackex/xcode-device/Build/Products/Release-iphoneos/Trackex.app/Watch/TrackexWatch.app"
logged "checks the iPhone lock state" "devicectl device info lockState --device PHONE-UDID"
not_logged "never installs on the iPad" "IPAD-UDID"
not_logged "never installs on a simulator" "SIM-1"
counter_last "build recorded in the counter" 13
if grep -q "^13 $sha " "$counter"; then pass "counter records the commit"; else flunk "counter records the commit"; fi
if [ -z "$(git -C "$repo" status --porcelain)" ]; then pass "tree stays clean"; else flunk "tree stays clean"; fi
run_case "next install takes the next number" 0 "build: 14 commit: $sha" --
run_case "explicit higher build number is used" 0 "build: 40 commit: $sha" -- --build-number 40
counter_last "explicit build recorded" 40
run_case "the build counter has no default" 1 "TRACKEX_BUILDS_FILE is not set" TRACKEX_BUILDS_FILE= --
not_logged "a missing counter setting builds nothing" "xcodebuild"

# Device choice.
seed_counter
run_case "two iPhones need --device" 1 "more than one iPhone" STUB_PHONES=2 --
not_logged "ambiguous iPhone builds nothing" "xcodebuild"
run_case "--device by name" 0 "build: 13" STUB_PHONES=2 -- --device "Spare iPhone"
logged "installs on the named iPhone" "devicectl device install app --device SPARE-UDID"
run_case "--device by UDID, any case" 0 "build: 14" STUB_PHONES=2 -- --device phone-udid
logged "installs on the iPhone with that UDID" "devicectl device install app --device PHONE-UDID"
run_case "--device naming no iPhone is a G step" 3 "devicectl lists no iPhone named 'Nope'" -- --device Nope
run_case "--device naming the iPad is refused" 3 "no iPhone named 'Test-iPad'" -- --device Test-iPad
run_case "--device without a value is usage" 2 "usage:" -- --device

# Dirty tree: untracked and modified files refuse before anything else.
seed_counter
touch "$repo/stray.txt"
run_case "untracked file refuses install" 1 "working tree is dirty" --
not_logged "dirty tree asks no device" "devicectl"
not_logged "dirty tree builds nothing" "xcodebuild"
rm "$repo/stray.txt"
echo "# local edit" >>"$repo/Config/Release.env"
run_case "modified file refuses install" 1 "working tree is dirty" --
git -C "$repo" checkout -q -- Config/Release.env
counter_last "dirty tree records no build" 7

# Lower build number.
run_case "build number equal to the highest refuses" 1 "build number 12 is not above the highest earlier build 12" \
  -- --build-number 12
not_logged "lower build number builds nothing" "xcodebuild"
run_case "lower build number refuses" 1 "build number 5 is not above the highest earlier build 12" -- --build-number 5
not_logged "lower build number installs nothing" "device install"
run_case "non-numeric build number refuses" 1 "build number must be a positive integer" -- --build-number 0x1
echo "1.2 ddd 2026-01-04T00:00:00Z" >>"$counter"
run_case "unreadable counter refuses" 1 "could not read the earlier build numbers" --
not_logged "unreadable counter builds nothing" "xcodebuild"
seed_counter

# Missing or unready iPhone: each says what is wrong and the G step, before any build.
run_case "missing iPhone is a G step" 3 "G STEP: the iPhone is not connected: devicectl lists no physical iPhone." STUB_PHONE=none --
said "missing iPhone names the step" "Connect the iPhone to this Mac"
not_logged "missing iPhone builds nothing" "xcodebuild"
run_case "disconnected iPhone is a G step" 3 "the iPhone 'Test-iPhone' is not connected (devicectl state: unavailable)" \
  STUB_PHONE=unavailable --
not_logged "disconnected iPhone builds nothing" "xcodebuild"
cp "$counter" "$work/counter.saved"
run_case "idle iPhone and watch are woken and installed" 0 "watch 'Ultra 2' (WATCH-UDID, direct)" STUB_PHONE=idle STUB_WATCH=idle --
logged "idle iPhone is woken" "devicectl device info details --device CD-PHONE-UDID"
cp "$work/counter.saved" "$counter"
run_case "idle phone at check installs after lock probe" 0 "build: 13" STUB_PHONE=idle-stays --
logged "idle phone lock probe runs" "device info lockState --device PHONE-UDID"
cp "$work/counter.saved" "$counter"
run_case "idle phone failing probe is a G step" 3 "did not answer" STUB_PHONE=idle-stays STUB_LOCK_FAIL=1 --
run_case "idle watch at check installs directly" 0 "watch 'Ultra 2' (WATCH-UDID, direct)" STUB_WATCH=idle-stays --
logged "idle watch details probe runs" "device info details --device WATCH-UDID"
cp "$work/counter.saved" "$counter"
run_case "idle watch with failed probe goes through phone" 0 "gets the Watch app through the iPhone" STUB_WATCH=idle-stays STUB_DETAILS_FAIL=WATCH-UDID --
cp "$work/counter.saved" "$counter"
run_case "locked iPhone is a G step" 3 "the iPhone 'Test-iPhone' is locked." STUB_LOCKED=1 --
said "locked iPhone names the step" "Unlock the iPhone"
not_logged "locked iPhone builds nothing" "xcodebuild"
run_case "Developer Mode off is a G step" 3 "Developer Mode is off on the iPhone 'Test-iPhone'." STUB_PHONE=devmode-off --
said "Developer Mode names the step" "Settings > Privacy & Security > Developer Mode"
run_case "untrusted iPhone is a G step" 3 "is not paired with this Mac (pairing state: unpaired)" STUB_PHONE=unpaired --
said "untrusted iPhone names the step" "Tap Trust"

# Missing watch.
run_case "missing watch is a G step" 3 "the Apple Watch is not paired or not reachable: devicectl lists no watch." STUB_WATCH=none --
said "missing watch names the step" "open the Watch app and check that the Ultra 2 is paired"
not_logged "missing watch builds nothing" "xcodebuild"
not_logged "missing watch installs nothing" "device install"
run_case "unpaired watch is a G step" 3 "the Apple Watch 'Ultra 2' is not paired (pairing state: unpaired)" STUB_WATCH=unpaired --
not_logged "unpaired watch builds nothing" "xcodebuild"
run_case "watch out of direct reach goes through the phone" 0 "build: 13 commit: $sha" STUB_WATCH=unavailable --
said "through the phone is said" "gets the Watch app through the iPhone"
logged "phone install carries the Watch app" "devicectl device install app --device PHONE-UDID"
not_logged "no direct watch install" "--device WATCH-UDID"
counter_last "through-the-phone build recorded" 13
seed_counter

# Xcode without the team account, and other build failures.
run_case "Xcode not signed in is a G step" 3 "G STEP: Xcode is not signed in to the team NPSQV9WYS5" STUB_BUILD_FAIL=signin --
said "sign-in names the step" "Open Xcode > Settings > Accounts"
not_logged "sign-in failure installs nothing" "device install"
counter_last "failed build records no number" 7
run_case "compile failure is a failure" 1 "xcodebuild build failed" STUB_BUILD_FAIL=compile --
run_case "build without the watch app refuses" 1 "Watch/TrackexWatch.app/Info.plist" STUB_NO_WATCH=1 --
not_logged "app without the watch app is not installed" "device install"
widget="Trackex.app/Watch/TrackexWatch.app/PlugIns/TrackexWatchWidget.appex"
run_case "build without the widget refuses" 1 "$widget/Info.plist" STUB_WIDGET=none --
not_logged "app without the widget is not installed" "device install"
run_case "widget with another bundle ID refuses" 1 "$widget: bundle ID is 'com.magrathean.trackex.watchkitapp.other'" STUB_WIDGET=id --
run_case "widget of another build refuses" 1 "$widget: build number is '9', expected '13'" STUB_WIDGET=build --
run_case "widget of another commit refuses" 1 "$widget: TrackexCommit is '0000000', expected '$sha'" STUB_WIDGET=commit --
not_logged "app with a wrong widget is not installed" "device install"
counter_last "a refused widget records no number" 7
run_case "wrong signing team refuses" 1 "not signed by team NPSQV9WYS5" STUB_TEAM=XXXXXXXXXX --
not_logged "wrongly signed app is not installed" "device install"

# Install failures: the number stays used.
run_case "failed iPhone install fails" 1 "installing on the iPhone 'Test-iPhone' failed" STUB_INSTALL_FAIL=phone --
counter_last "failed install keeps its number" 13
run_case "failed watch install fails" 1 "installing on the watch 'Ultra 2' failed" STUB_INSTALL_FAIL=watch --
run_case "next build after failures is above them" 0 "build: 15 commit: $sha" --

seed_counter
run_case "watch disk error retries successfully" 0 "build: 13" STUB_DISK_ERROR=12040 --
logged "retry waits 20 seconds" "sleep 20"
logged "retry wakes watch" "device info details --device WATCH-UDID"
if [ "$(grep -c 'device install app --device WATCH-UDID' "$log")" -eq 2 ]; then pass "watch installs twice"; else flunk "watch installs twice"; fi
counter_last "retry uses recorded build" 13
run_case "watch disk error twice is a G step" 3 "G STEP: installing on the watch 'Ultra 2' failed after a retry" STUB_DISK_ERROR=12018 STUB_DISK_FAILURES=2 --
if [ "$(grep -c 'device install app --device WATCH-UDID' "$log")" -eq 2 ]; then pass "watch retry is bounded"; else flunk "watch retry is bounded"; fi

# Preflight: no device, no signing, no Apple; the counter is never written.
seed_counter
preflight_never() { # preflight_never <case>: the calls a preflight must not make
  not_logged "$1 asks no device" "devicectl "
  not_logged "$1 signs nothing" "codesign -"
  not_logged "$1 asks Apple for no profiles" "-allowProvisioningUpdates"
  not_logged "$1 calls no App Store Connect" "asc "
  counter_last "$1 records no build" 7
}
run_case "preflight ready" 0 "preflight: ready, connect the iPhone and the watch" -- --preflight
said "preflight tools line" "ok   tools: xcodegen, xcodebuild, jq and xcrun devicectl present"
said "preflight config line" "ok   config: Config/Release.env has TEAM_ID NPSQV9WYS5"
said "preflight identity line" "ok   signing identity: a valid Apple Development identity for team NPSQV9WYS5"
said "preflight Xcode account is best effort" "ok   Xcode account: Xcode lists team NPSQV9WYS5 (best effort"
said "preflight tree line" "ok   working tree: clean"
said "preflight space line" "ok   build space:"
said "preflight counter line" "the install takes build 13"
said "preflight build line" "ok   Release build: unsigned Release build for generic iOS succeeded"
logged "preflight finds devicectl without a device" "xcrun --find devicectl"
logged "preflight reads the signing identities" "security find-identity -v -p codesigning"
logged "preflight builds unsigned" "CODE_SIGNING_ALLOWED=NO"
logged "preflight builds Release for devices" "-configuration Release -destination generic/platform=iOS "
logged "preflight warms the install's derived data" "-derivedDataPath $work/builds/trackex/xcode-device "
logged "preflight builds the next build number" "CURRENT_PROJECT_VERSION=13 TRACKEX_COMMIT=$sha"
preflight_never "preflight ready"
if [ -z "$(git -C "$repo" status --porcelain)" ]; then pass "preflight leaves the tree clean"; else flunk "preflight leaves the tree clean"; fi

run_case "preflight missing identity is G's" 3 "FAIL signing identity: no valid Apple Development identity for team NPSQV9WYS5 in the keychain. G: in Xcode > Settings > Accounts" \
  STUB_IDENTITY=none -- --preflight
said "missing identity names who fixes it" "preflight: not ready; G to fix: signing identity; see the FAIL lines above"
logged "missing identity still warms the build" "CODE_SIGNING_ALLOWED=NO"
preflight_never "missing identity"
run_case "preflight identity for another team is G's" 3 "FAIL signing identity: no valid Apple Development identity for team NPSQV9WYS5" \
  STUB_IDENTITY=other-team -- --preflight

touch "$repo/stray.txt"
run_case "preflight dirty tree is the lead's" 1 "FAIL working tree: dirty (1 paths, first: stray.txt). lead: commit or remove the changes" \
  -- --preflight
said "dirty tree names who fixes it" "preflight: not ready; lead to fix: working tree;"
preflight_never "dirty tree"
rm "$repo/stray.txt"

run_case "preflight build failure is the lead's" 1 "FAIL Release build: xcodebuild failed; full log: $work/builds/trackex/device/preflight." \
  STUB_BUILD_FAIL=compile -- --preflight
said "build failure shows the log tail" "error: cannot find 'Foo' in scope"
said "build failure names who fixes it" "lead to fix: Release build;"
preflight_never "build failure"
run_case "preflight build without the watch app is the lead's" 1 "FAIL Release build: the built app is wrong: missing" \
  STUB_NO_WATCH=1 -- --preflight
said "missing watch app names the file" "Watch/TrackexWatch.app/Info.plist"
run_case "preflight build without the widget is the lead's" 1 "FAIL Release build: the built app is wrong: missing" \
  STUB_WIDGET=none -- --preflight
said "missing widget names the file" "$widget/Info.plist"
for fault in "id|bundle ID is 'com.magrathean.trackex.watchkitapp.other'" "build|build number is '9', expected '13'" \
  "commit|TrackexCommit is '0000000', expected '$sha'"; do
  run_case "preflight build with a wrong widget is the lead's: ${fault%%|*}" 1 "$widget: ${fault#*|}" \
    STUB_WIDGET="${fault%%|*}" -- --preflight
done

touch "$repo/stray.txt"
run_case "preflight lead and G problems: lead first" 1 "preflight: not ready; lead to fix: working tree; G to fix: signing identity, Xcode account;" \
  STUB_IDENTITY=none TRACKEX_XCODE_PREFS="$work/xcode-other.plist" -- --preflight
rm "$repo/stray.txt"
run_case "preflight Xcode without the team is G's" 3 "FAIL Xcode account: Xcode's preferences list no account for team NPSQV9WYS5 (best effort). G: open Xcode > Settings > Accounts" \
  TRACKEX_XCODE_PREFS="$work/xcode-other.plist" -- --preflight
run_case "preflight without Xcode preferences is G's" 3 "Xcode's preferences list no account for team NPSQV9WYS5" \
  TRACKEX_XCODE_PREFS="$work/absent.plist" -- --preflight
run_case "preflight unreadable Xcode preferences only warns" 0 "warn Xcode account: Xcode's preferences could not be read" \
  TRACKEX_XCODE_PREFS="$work/xcode-garbage.plist" -- --preflight

mkdir -p "$work/bin-no-xcodegen"
for f in "$work/bin/"*; do [ "$(basename "$f")" = xcodegen ] || ln -s "$f" "$work/bin-no-xcodegen/"; done
ln -s "$(command -v jq)" "$work/bin-no-xcodegen/jq"
run_case "preflight missing xcodegen is the lead's" 1 "FAIL tools: missing xcodegen. lead: install them" \
  PATH="$work/bin-no-xcodegen:/usr/bin:/bin:/usr/sbin" -- --preflight
said "missing tool skips the build" "skip Release build: not run until"
not_logged "missing tool builds nothing" "xcodebuild"
run_case "preflight missing devicectl is the lead's" 1 "FAIL tools: missing xcrun devicectl." STUB_NO_DEVICECTL=1 -- --preflight
not_logged "missing devicectl builds nothing" "xcodebuild"

run_case "preflight low space is the lead's" 1 "below 999999999 GB. lead: free space on that volume" \
  TRACKEX_PREFLIGHT_MIN_FREE_GB=999999999 -- --preflight
not_logged "low space builds nothing" "xcodebuild"

mkdir -p "$work/ro"
chmod 555 "$work/ro"
run_case "preflight counter that cannot be written is the lead's" 1 "FAIL build counter: $work/ro/records/builds.txt cannot be written." \
  TRACKEX_BUILDS_FILE="$work/ro/records/builds.txt" -- --preflight
chmod 755 "$work/ro"
run_case "preflight counter in a new directory is fine" 0 "the install takes build 1" \
  TRACKEX_BUILDS_FILE="$work/new/records/builds.txt" -- --preflight
if [ ! -e "$work/new" ]; then pass "preflight creates no counter"; else flunk "preflight creates no counter"; fi
echo "1.2 ddd 2026-01-04T00:00:00Z" >>"$counter"
run_case "preflight unreadable counter is the lead's" 1 "FAIL build counter: could not read the earlier build numbers" -- --preflight
seed_counter

# A Package.resolved that cannot be saved (here a link to nothing) stops the run before the build, and says so.
echo Package.resolved >>"$repo/.git/info/exclude"
ln -s nowhere "$repo/Package.resolved"
run_case "preflight names a Package.resolved it cannot save" 1 \
  "FAIL Release build: could not save Package.resolved, so nothing was built. lead: check the disk" -- --preflight
not_logged "preflight without the saved file builds nothing" "xcodebuild"
run_case "install names a Package.resolved it cannot save" 1 "FAIL: could not save Package.resolved, so nothing was built" --
not_logged "install without the saved file builds nothing" "xcodebuild"
rm "$repo/Package.resolved"

bad="$work/repo-bad"
git init -q -b main "$bad"
mkdir -p "$bad/Config"
grep -v '^WATCH_BUNDLE_ID=' "$src/Config/Release.env" >"$bad/Config/Release.env"
git -C "$bad" add -A
git -C "$bad" -c user.name=t -c user.email=t@example.invalid commit -q -m fixture
run_case "preflight incomplete config is the lead's" 1 "FAIL config: Config/Release.env lacks WATCH_BUNDLE_ID. lead:" \
  TRACKEX_ROOT="$bad" -- --preflight
not_logged "incomplete config builds nothing" "xcodebuild"
sed -i '' 's/^TEAM_ID=.*/TEAM_ID=team/' "$bad/Config/Release.env"
run_case "preflight malformed team is the lead's" 1 "lacks WATCH_BUNDLE_ID TEAM_ID (not a 10-character team ID: team)" \
  TRACKEX_ROOT="$bad" -- --preflight
said "malformed team skips the identity check" "skip signing identity: needs TEAM_ID"
grep -v '^WIDGET_BUNDLE_ID=' "$src/Config/Release.env" >"$bad/Config/Release.env"
run_case "preflight without the widget's ID is the lead's" 1 "FAIL config: Config/Release.env lacks WIDGET_BUNDLE_ID. lead:" \
  TRACKEX_ROOT="$bad" -- --preflight
not_logged "config without the widget's ID builds nothing" "xcodebuild"

run_case "preflight with --device is usage" 2 "usage:" -- --preflight --device x
run_case "preflight with --build-number is usage" 2 "usage:" -- --build-number 50 --preflight
run_case "preflight without CLEAN_DEV_BUILDS refuses" 1 "CLEAN_DEV_BUILDS is not set" CLEAN_DEV_BUILDS= -- --preflight

# Overlapping runs: one holds the build root, so a second neither picks a number nor builds.
seed_counter
mkdir -p "$work/builds/trackex/device/install.lock"
sleep 300 &
holder=$!
echo "$holder" >"$work/builds/trackex/device/install.lock/pid"
run_case "a second run while one holds the lock refuses" 1 "another install-device.sh run (process $holder)" --
not_logged "the refused run built nothing" "xcodebuild"
if [ -z "$(tail -n 1 "$counter" | grep -v '^7 ')" ]; then pass "the refused run recorded no number"; else flunk "the refused run recorded a number"; fi
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
run_case "a lock left by a process that has gone is taken over" 0 "build: 13 commit: $sha" --
if [ ! -e "$work/builds/trackex/device/install.lock" ]; then pass "the lock is released at exit"; else flunk "the lock is released at exit"; fi

# A counter in any of these states gives two installs rising numbers, and both stay recorded. A last line without its
# newline must not take the next record onto itself.
record='12 bbb 2026-01-02T00:00:00Z'
for state in "empty|" "terminated|$record\n" "unterminated|$record" \
  "commented|# build commit utc\n\n$record\n# a note\n" "unterminated comment|$record\n# a note"; do
  name="${state%%|*}"
  printf '%b' "${state#*|}" >"$counter"
  first=13
  [ "$name" != empty ] || first=1
  run_case "first install, $name counter" 0 "build: $first commit: $sha" --
  run_case "second install, $name counter" 0 "build: $((first + 1)) commit: $sha" --
  if [ "$(grep -cE "^($first|$((first + 1))) $sha [^ ]+Z\$" "$counter")" -eq 2 ]; then
    pass "both records are whole lines, $name counter"
  else
    flunk "both records are whole lines, $name counter"
  fi
done

# Malformed records, among them two joined on one line, stop the run and leave the file as it is.
for bad_line in "12 bbb 2026-01-02T00:00:00Z13 ccc 2026-01-03T00:00:00Z" "12" "12 bbb" "x bbb 2026-01-02T00:00:00Z"; do
  printf '%s' "$bad_line" >"$counter"
  run_case "malformed counter refuses: $bad_line" 1 "could not read the earlier build numbers" --
  not_logged "malformed counter builds nothing: $bad_line" "xcodebuild"
  if [ "$(cat "$counter")" = "$bad_line" ]; then pass "malformed counter is untouched: $bad_line"; else flunk "malformed counter was changed: $bad_line"; fi
done
seed_counter

# The lock itself, with its functions taken out of the script. A contender takes the lock, says so, and holds it
# until the file "leave" appears. The stand-in for rm lines up two runs that remove the same lock directory: the first
# waits for the second to decide the same, and the second waits until the first is inside.
race="$work/race"
lock="$race/trackex/device/install.lock"
mkdir -p "$race/bin"
cat >"$race/bin/rm" <<EOF
#!/bin/sh
if [ "\$1" = -rf ] && [ "\$2" = "$lock" ]; then
  if mkdir "$race/first" 2>/dev/null; then want="$race/second"; else : >"$race/second"; want="$race/inside"; fi
  i=0; while [ ! -e "\$want" ] && [ "\$i" -lt 100 ]; do /bin/sleep 0.05; i=\$((i + 1)); done
fi
exec /bin/rm "\$@"
EOF
chmod +x "$race/bin/rm"
{
  echo 'set -euo pipefail'
  echo 'fail() { echo "FAIL: $*" >&2; exit 1; }'
  echo 'trackex_restore_package_resolved() { :; }'
  grep '^install_lock=' "$script"
  for f in in_lock_guard acquire_install_lock release_install_lock end_install; do
    sed -n "/^$f() {\$/,/^}\$/p" "$script"
  done
  echo 'acquire_install_lock'
  echo ': >"$RACE/inside"; : >"$RACE/in.$1"'
  echo 'i=0; while [ ! -e "$RACE/leave" ] && [ "$i" -lt 600 ]; do /bin/sleep 0.05; i=$((i + 1)); done'
} >"$race/contender.sh"
contend() { # contend <name>: starts a contender in the background
  RACE="$race" CLEAN_DEV_BUILDS="$race" PATH="$race/bin:$PATH" bash "$race/contender.sh" "$1" >"$race/$1.log" 2>&1 &
}
wait_for() { # wait_for <command>...: until it succeeds, for at most 20 seconds
  local i=0
  until "$@"; do
    [ "$i" -lt 400 ] || return 1
    /bin/sleep 0.05
    i=$((i + 1))
  done
}
settled() { [ -e "$race/in.$1" ] || ! kill -0 "$2" 2>/dev/null; }
stale_lock() {
  rm -rf "$race/trackex" "$race/first" "$race/second" "$race/inside" "$race/leave" "$race"/in.*
  mkdir -p "$lock"
  true &
  local gone=$!
  wait "$gone"
  echo "$gone" >"$lock/pid"
}

stale_lock
contend a; a=$!
contend b; b=$!
wait_for settled a "$a" || flunk "contender a neither entered nor stopped"
wait_for settled b "$b" || flunk "contender b neither entered nor stopped"
entered=0
for f in "$race"/in.*; do [ ! -e "$f" ] || entered=$((entered + 1)); done
if [ "$entered" -eq 1 ]; then
  pass "one of two runs behind a stale lock proceeds"
else
  flunk "$entered of two runs behind a stale lock proceeded, want 1"
  cat "$race/a.log" "$race/b.log"
fi
if grep -qF "another install-device.sh run" "$race/a.log" "$race/b.log"; then
  pass "the other one says that a run holds the lock"
else
  flunk "the other one does not say that a run holds the lock"
fi
: >"$race/leave"
wait "$a" "$b"
if [ ! -e "$lock" ]; then pass "the run that proceeded releases the lock"; else flunk "the lock was left behind"; fi

# An old owner that cleans up late: the lock has since passed to another process, and stays.
stale_lock
contend a; a=$!
wait_for [ -e "$race/in.a" ] || flunk "the old owner did not take the stale lock"
/bin/sleep 60 &
newer=$!
echo "$newer" >"$lock/pid"
: >"$race/leave"
wait "$a"
if [ "$(cat "$lock/pid" 2>/dev/null)" = "$newer" ]; then
  pass "a late clean-up leaves the newer owner's lock"
else
  flunk "a late clean-up removed the newer owner's lock"
fi
kill "$newer" 2>/dev/null; wait "$newer" 2>/dev/null
rm -rf "$lock"

# Usage.
run_case "missing CLEAN_DEV_BUILDS refuses" 1 "CLEAN_DEV_BUILDS is not set" CLEAN_DEV_BUILDS= --
run_case "unknown flag is usage error" 2 "usage:" -- --testflight

echo "passed: $passed, failed: $failed"
[ "$failed" -eq 0 ]
