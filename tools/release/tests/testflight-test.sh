#!/usr/bin/env bash
# Tests for tools/release/testflight.sh with stubbed asc, op-cached, xcodegen,
# xcodebuild and codesign in a throwaway repository. Covers the upload path, a
# dirty tree, a lower build number, an external group and setup's G step.
# Run by tools/release/tests/run.sh.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../testflight.sh"
src="$(cd "$here/../../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/testflight-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/bin"
for tool in asc op-cached xcodegen xcodebuild codesign; do
  cp "$here/$tool-stub" "$work/bin/$tool"
  chmod +x "$work/bin/$tool"
done

# A throwaway repository with the release config and the declaration files setup checks.
repo="$work/repo"
git init -q -b main "$repo"
for f in Config/Release.env App/iOS/Info.plist App/Watch/Info.plist App/iOS/Trackex.entitlements \
  App/Watch/TrackexWatch.entitlements App/WatchWidget/TrackexWatchWidget.entitlements; do
  mkdir -p "$repo/$(dirname "$f")"
  cp "$src/$f" "$repo/$f"
done
git -C "$repo" add -A
git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -q -m fixture
sha="$(git -C "$repo" rev-parse HEAD)"

passed=0
failed=0
out="$work/out"
log="$work/log"

# run_case <name> <expected exit> <expected output fragment> [VAR=value ...] -- <args>
run_case() {
  local name="$1" want_rc="$2" want_text="$3" rc
  shift 3
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ $# -gt 0 ] && shift
  : > "$log"
  (
    cd "$repo" || exit 99
    unset ASC_PROFILE ASC_KEY_ID ASC_ISSUER_ID ASC_PRIVATE_KEY_PATH
    export SKIP_DSYM_UPLOAD=1 PATH="$work/bin:$PATH" STUB_LOG="$log" STUB_WORK="$work" TRACKEX_ROOT="$repo" \
      CLEAN_DEV_BUILDS="$work/builds"
    for e in "${envs[@]+"${envs[@]}"}"; do export "${e?}"; done
    "$script" "$@"
  ) > "$out" 2>&1
  rc=$?
  if [ "$rc" -eq "$want_rc" ] && grep -qF -- "$want_text" "$out"; then
    passed=$((passed + 1)); echo "PASS $name"
  else
    failed=$((failed + 1))
    echo "FAIL $name: exit $rc (want $want_rc), output lacks '$want_text':"
    sed 's/^/    /' "$out"
  fi
}

# logged <name> <fragment>: the last case made a call containing this fragment.
logged() {
  if grep -qF -- "$2" "$log"; then
    passed=$((passed + 1)); echo "PASS $1"
  else
    failed=$((failed + 1)); echo "FAIL $1: call log lacks '$2':"; sed 's/^/    /' "$log"
  fi
}

# not_logged <name> <fragment>: the last case made no call containing this fragment.
not_logged() {
  if grep -qF -- "$2" "$log"; then
    failed=$((failed + 1)); echo "FAIL $1: call log has '$2':"; sed 's/^/    /' "$log"
  else
    passed=$((passed + 1)); echo "PASS $1"
  fi
}

# Upload: earlier builds 3, 12 and 7, so the next build is 13.
run_case "upload stamps and prints the build identity" 0 "build: 13 commit: $sha" -- upload
logged "build number above every earlier one" "CURRENT_PROJECT_VERSION=13"
logged "commit stamped as TRACKEX_COMMIT" "TRACKEX_COMMIT=$sha"
logged "archive is for devices" "-destination generic/platform=iOS"
logged "credentials come from op-cached" "op-cached --path op://Personal/"
logged "uploads under the app record of the bundle" "apps list --bundle-id com.magrathean.trackex"
logged "uploads the exported package" "builds upload --app app-1 --ipa $work/builds/trackex/release/13."
logged "adds the build to the internal group by ID" "builds add-groups --build-id bld-new --group grp-1"
not_logged "never touches the external group" "grp-other --"
not_logged "never submits for beta review" "--submit"
if [ -z "$(git -C "$repo" status --porcelain)" ]; then
  passed=$((passed + 1)); echo "PASS tree stays clean"
else
  failed=$((failed + 1)); echo "FAIL tree stays clean"
fi
run_case "explicit higher build number is used" 0 "build: 40 commit: $sha" -- upload --build-number 40
run_case "first build of a new app is 1" 0 "build: 1 commit: $sha" STUB_BUILDS= -- upload
run_case "build ID found by number when the receipt lacks it" 0 "build: 13" STUB_UPLOAD='{}' -- upload
logged "build looked up by number" "builds add-groups --build-id bld-found --group grp-1"

# Dirty tree: untracked and modified files both refuse before anything else.
touch "$repo/stray.txt"
run_case "untracked file refuses upload" 1 "working tree is dirty" -- upload
not_logged "dirty tree reads no credentials" "op-cached"
not_logged "dirty tree builds nothing" "xcodebuild"
rm "$repo/stray.txt"
echo "# local edit" >> "$repo/Config/Release.env"
run_case "modified file refuses upload" 1 "working tree is dirty" -- upload
git -C "$repo" checkout -q -- Config/Release.env

# Lower build number.
run_case "build number equal to the highest refuses" 1 "build number 12 is not above the highest earlier build 12" \
  -- upload --build-number 12
not_logged "lower build number builds nothing" "xcodebuild"
run_case "lower build number refuses" 1 "build number 5 is not above the highest earlier build 12" \
  -- upload --build-number 5
not_logged "lower build number uploads nothing" "builds upload"
run_case "unreadable build list refuses" 1 "asc builds list failed" STUB_BUILDS=FAIL -- upload
not_logged "unreadable build list builds nothing" "xcodebuild"
run_case "non-integer earlier build refuses" 1 "could not read the earlier build numbers" STUB_BUILDS="12 1.2" -- upload
run_case "non-numeric build number is refused" 1 "build number must be a positive integer" -- upload --build-number 0x1
run_case "exported package with another build number refuses" 1 "build number is '9', expected '13'" \
  STUB_EXPORT_BUILD=9 -- upload
not_logged "mismatched package is not uploaded" "builds upload"

# External group.
run_case "external group refuses" 1 "is external; builds go to the internal group only" STUB_GROUP_INTERNAL=false -- upload
not_logged "external group builds nothing" "xcodebuild"
not_logged "external group adds nothing" "add-groups"
run_case "missing group refuses" 1 "TestFlight group 'Trackex Internal' not found" STUB_GROUPS=none -- upload
run_case "build left in an external group fails" 1 "is in 1 external group(s)" STUB_EXTERNAL=1 -- upload

# Other refusals.
run_case "missing app record points to setup" 1 "no App Store Connect app record for com.magrathean.trackex" \
  STUB_APP=none -- upload
run_case "archive without the watch app refuses" 1 "Watch/TrackexWatch.app/Info.plist" STUB_NO_WATCH=1 -- upload
run_case "wrong signing team refuses" 1 "not signed by team NPSQV9WYS5" STUB_TEAM=XXXXXXXXXX -- upload
run_case "missing CLEAN_DEV_BUILDS refuses" 1 "CLEAN_DEV_BUILDS is not set" CLEAN_DEV_BUILDS= -- upload
run_case "unknown command is usage error" 2 "usage:" -- publish
run_case "unknown upload flag is usage error" 2 "usage:" -- upload --external

# Setup.
run_case "setup without a web session is a G step" 3 "G STEP: the App Group" STUB_BUNDLES=missing -- setup
logged "setup creates the phone bundle ID" "bundle-ids create --identifier com.magrathean.trackex --name Trackex --platform IOS"
logged "setup creates the watch bundle ID" "bundle-ids create --identifier com.magrathean.trackex.watchkitapp "
logged "setup creates the widget bundle ID" "bundle-ids create --identifier com.magrathean.trackex.watchkitapp.widget "
logged "setup enables HealthKit" "bundle-ids capabilities add --bundle rid-new-com.magrathean.trackex --capability HEALTHKIT"
not_logged "setup creates no app record without a session" "web apps create"
run_case "setup with a web session completes" 0 "setup: complete (app app-1)" STUB_WEB=true STUB_APP=after-create STUB_GROUPS=none -- setup
not_logged "existing bundle IDs are not recreated" "bundle-ids create"
logged "App Group assigned to the watch app" "web app-groups assign --developer-team NPSQV9WYS5 --group ag-1 --bundle-id rid-com.magrathean.trackex.watchkitapp --confirm"
logged "App Group assigned to the widget" "--bundle-id rid-com.magrathean.trackex.watchkitapp.widget --confirm"
logged "app record created without renaming" "web apps create --name Trackex --bundle-id com.magrathean.trackex --sku TRACKEX --platform IOS --if-exists skip --auto-rename=false"
logged "internal group created" "testflight groups create --app app-1 --name Trackex Internal --internal"
run_case "setup stops when the app record is not created" 3 "G STEP: the app record" STUB_WEB=true STUB_APP=none -- setup
/usr/libexec/PlistBuddy -c 'Set :com.apple.security.application-groups:0 group.other' "$repo/App/Watch/TrackexWatch.entitlements"
run_case "setup refuses entitlements that disagree with the config" 1 "lacks the App Group group.com.magrathean.trackex.watch" -- setup
git -C "$repo" checkout -q -- App/Watch/TrackexWatch.entitlements

echo "passed: $passed, failed: $failed"
[ "$failed" -eq 0 ]
