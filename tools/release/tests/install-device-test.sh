#!/usr/bin/env bash
# Tests for tools/release/install-device.sh with stubbed xcrun devicectl,
# xcodegen, xcodebuild and codesign in a throwaway repository and a throwaway
# build counter. Covers the install path, a dirty tree, a lower build number, a
# missing or unready iPhone, a missing watch and Xcode without the team account.
# Run by tools/release/tests/run.sh.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../install-device.sh"
src="$(cd "$here/../../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/install-device-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/bin"
cp "$here/xcrun-stub" "$work/bin/xcrun"
for tool in xcodegen xcodebuild codesign; do
  cp "$here/$tool-stub" "$work/bin/$tool"
done
chmod +x "$work/bin/"*
# The script must reach Apple only through these stubs.
for tool in asc op-cached; do
  printf '#!/bin/sh\necho "%s must not be called" >&2\nexit 9\n' "$tool" >"$work/bin/$tool"
  chmod +x "$work/bin/$tool"
done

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
      CLEAN_DEV_BUILDS="$work/builds" TRACKEX_BUILDS_FILE="$counter"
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
run_case "counter outside the repository by default" 0 "build: 1 commit: $sha" HOME="$work/home" TRACKEX_BUILDS_FILE= --
if [ -f "$work/home/dev/machine/records/trackex/builds.txt" ]; then pass "default counter path"; else flunk "default counter path"; fi

# Device choice.
seed_counter
run_case "two iPhones need --device" 1 "more than one iPhone" STUB_PHONES=2 --
not_logged "ambiguous iPhone builds nothing" "xcodebuild"
run_case "--device by name" 0 "build: 13" STUB_PHONES=2 -- --device "Spare iPhone"
logged "installs on the named iPhone" "devicectl device install app --device SPARE-UDID"
run_case "--device by UDID, any case" 0 "build: 14" STUB_PHONES=2 -- --device phone-udid
logged "installs on the iPhone with that UDID" "devicectl device install app --device PHONE-UDID"
run_case "--device naming no iPhone is a G step" 3 "devicectl lists no iPhone named 'Nope'" -- --device Nope
run_case "--device naming the iPad is refused" 3 "no iPhone named 'bolyki-iPad'" -- --device bolyki-iPad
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
run_case "disconnected iPhone is a G step" 3 "the iPhone 'bolyki-iPhone' is not connected (devicectl state: unavailable)" \
  STUB_PHONE=unavailable --
not_logged "disconnected iPhone builds nothing" "xcodebuild"
run_case "locked iPhone is a G step" 3 "the iPhone 'bolyki-iPhone' is locked." STUB_LOCKED=1 --
said "locked iPhone names the step" "Unlock the iPhone"
not_logged "locked iPhone builds nothing" "xcodebuild"
run_case "Developer Mode off is a G step" 3 "Developer Mode is off on the iPhone 'bolyki-iPhone'." STUB_PHONE=devmode-off --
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
run_case "wrong signing team refuses" 1 "not signed by team NPSQV9WYS5" STUB_TEAM=XXXXXXXXXX --
not_logged "wrongly signed app is not installed" "device install"

# Install failures: the number stays used.
run_case "failed iPhone install fails" 1 "installing on the iPhone 'bolyki-iPhone' failed" STUB_INSTALL_FAIL=phone --
counter_last "failed install keeps its number" 13
run_case "failed watch install fails" 1 "installing on the watch 'Ultra 2' failed" STUB_INSTALL_FAIL=watch --
run_case "next build after failures is above them" 0 "build: 15 commit: $sha" --

# Usage.
run_case "missing CLEAN_DEV_BUILDS refuses" 1 "CLEAN_DEV_BUILDS is not set" CLEAN_DEV_BUILDS= --
run_case "unknown flag is usage error" 2 "usage:" -- --testflight

echo "passed: $passed, failed: $failed"
[ "$failed" -eq 0 ]
