#!/usr/bin/env bash
# Source: Termex (scripts/release_to_asc.sh): archive, export and IPA checks,
# reworked for trackex with the asc CLI and op-cached credentials.
#
# Usage:
#   tools/release/testflight.sh upload [--build-number <n>]
#   tools/release/testflight.sh setup
#
# upload: refuses a dirty tree, archives the iPhone app with its embedded Watch
# app, stamps TRACKEX_COMMIT (HEAD) and a build number above every earlier build
# of the app, uploads it under BUNDLE_ID, adds it to the internal TestFlight
# group only and prints `build: <n> commit: <sha>`.
# setup: makes sure the bundle IDs, the App Group, the HealthKit capability, the
# app record and the internal group exist. App Group and app record creation
# need an Apple Account web session; without one it prints the G step, exit 3.
#
# Identity comes from Config/Release.env; App Store Connect credentials come
# from op-cached only. Build output goes under $CLEAN_DEV_BUILDS/trackex/release.
# Exit codes: 0 done, 1 failure, 2 usage, 3 a step needs G.
set -euo pipefail

usage() { echo "usage: $0 upload [--build-number <n>] | setup" >&2; exit 2; }
fail() { echo "FAIL: $*" >&2; exit 1; }
say() { echo "==> $*" >&2; }

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${TRACKEX_ROOT:-$(git -C "$here" rev-parse --show-toplevel)}"
config="$ROOT/Config/Release.env"
. "$here/../../scripts/package-resolved-guard.sh"

# conf <KEY>: the value of KEY in Config/Release.env (the file is never sourced).
conf() {
  local v
  v="$(grep -E "^$1=" "$config" | head -n 1 | cut -d= -f2-)" || true
  [ -n "$v" ] || fail "$1 is missing from Config/Release.env"
  printf '%s' "$v"
}

# ascj <args...>: runs asc with JSON output; on failure shows its error and stops.
ascj() {
  local out
  if ! out="$(asc "$@" --output json 2>&1)"; then
    fail "asc $1 $2 failed: $out"
  fi
  printf '%s' "$out"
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

# Credentials from 1Password through op-cached only; the values never reach
# the terminal. A complete environment set makes asc skip stored profiles.
load_credentials() {
  local item
  item="$(conf ASC_OP_ITEM)"
  ASC_KEY_ID="$(op-cached "$item/key_id")" || fail "op-cached could not read key_id"
  ASC_ISSUER_ID="$(op-cached "$item/issuer_id")" || fail "op-cached could not read issuer_id"
  ASC_PRIVATE_KEY_PATH="$(op-cached --path "$item/credential")" \
    || fail "op-cached could not provide the private key file"
  [ -n "$ASC_KEY_ID" ] && [ -n "$ASC_ISSUER_ID" ] || fail "empty App Store Connect key id or issuer id"
  [ -s "$ASC_PRIVATE_KEY_PATH" ] || fail "App Store Connect private key file is missing or empty"
  unset ASC_PROFILE ASC_PRIVATE_KEY ASC_PRIVATE_KEY_B64 ASC_APP_ID ASC_BYPASS_KEYCHAIN
  export ASC_KEY_ID ASC_ISSUER_ID ASC_PRIVATE_KEY_PATH ASC_STRICT_AUTH=1
}

# app_id <bundle id>: the App Store Connect app ID, or empty when there is no record.
app_id() {
  ascj apps list --bundle-id "$1" \
    | jq -r --arg b "$1" '[.data[] | select(.attributes.bundleId == $b) | .id]
        | if length == 1 then .[0] elif length == 0 then empty
          else error("more than one app has bundle ID \($b)") end'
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

cmd_upload() {
  local requested=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --build-number)
        [ $# -ge 2 ] || usage
        requested="$2"; shift 2 ;;
      *) usage ;;
    esac
  done
  if [ -n "$requested" ] && ! [[ "$requested" =~ ^[1-9][0-9]*$ ]]; then
    fail "build number must be a positive integer: $requested"
  fi
  [ -n "${CLEAN_DEV_BUILDS:-}" ] || fail "CLEAN_DEV_BUILDS is not set; build output goes under \$CLEAN_DEV_BUILDS/trackex"

  require_clean_tree
  local commit bundle watch_bundle team group_name
  commit="$(git -C "$ROOT" rev-parse --verify 'HEAD^{commit}')" || fail "no HEAD commit"
  bundle="$(conf BUNDLE_ID)"
  watch_bundle="$(conf WATCH_BUNDLE_ID)"
  team="$(conf TEAM_ID)"
  group_name="$(conf TESTFLIGHT_GROUP)"
  load_credentials

  local app
  app="$(app_id "$bundle")" || fail "could not resolve the app record for $bundle"
  [ -n "$app" ] || fail "no App Store Connect app record for $bundle; run: $0 setup"

  # The target group must exist once and be internal; nothing goes to an external group.
  local groups group_id internal
  groups="$(ascj testflight groups list --app "$app" --paginate)"
  group_id="$(jq -r --arg n "$group_name" '[.data[] | select(.attributes.name == $n)]
      | if length == 1 then .[0].id else empty end' <<<"$groups")"
  [ -n "$group_id" ] || fail "TestFlight group '$group_name' not found exactly once for $bundle"
  internal="$(jq -r --arg id "$group_id" '.data[] | select(.id == $id) | .attributes.isInternalGroup' <<<"$groups")"
  [ "$internal" = true ] || fail "TestFlight group '$group_name' is external; builds go to the internal group only"

  # Every earlier build of the app, expired and failed ones included.
  local builds highest build
  builds="$(ascj builds list --app "$app" --processing-state all --paginate)"
  highest="$(jq -r '[.data[].attributes.version] as $v
      | if ($v | all(test("^[0-9]+$"))) then ($v | map(tonumber) | max // 0)
        else error("non-integer build number among \($v)") end' <<<"$builds")" \
    || fail "could not read the earlier build numbers"
  if [ -n "$requested" ]; then
    [ "$requested" -gt "$highest" ] \
      || fail "build number $requested is not above the highest earlier build $highest"
    build="$requested"
  else
    build=$((highest + 1))
  fi
  say "build $build (highest earlier $highest), commit $commit"

  local out archive export_dir options ipa app_dir
  mkdir -p "$CLEAN_DEV_BUILDS/trackex/release"
  out="$(mktemp -d "$CLEAN_DEV_BUILDS/trackex/release/$build.XXXXXX")"
  archive="$out/Trackex.xcarchive"
  export_dir="$out/export"
  options="$out/ExportOptions.plist"

  say "archiving"
  trackex_guard_package_resolved
  (cd "$ROOT" && xcodegen generate --quiet) || fail "xcodegen generate failed"
  xcodebuild archive \
    -project "$ROOT/Trackex.xcodeproj" -scheme Trackex -configuration Release \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$CLEAN_DEV_BUILDS/trackex/xcode-release" \
    -clonedSourcePackagesDirPath "$CLEAN_DEV_BUILDS/trackex/xcode-packages" \
    -archivePath "$archive" \
    -authenticationKeyPath "$ASC_PRIVATE_KEY_PATH" \
    -authenticationKeyID "$ASC_KEY_ID" \
    -authenticationKeyIssuerID "$ASC_ISSUER_ID" \
    -allowProvisioningUpdates -quiet \
    DEVELOPMENT_TEAM="$team" CURRENT_PROJECT_VERSION="$build" TRACKEX_COMMIT="$commit" \
    || fail "xcodebuild archive failed"
  trackex_restore_package_resolved
  require_clean_tree

  if [ "${SKIP_DSYM_UPLOAD:-0}" != 1 ]; then
    say "uploading dSYMs to the crash backend"
    "$ROOT/scripts/upload-dsyms.sh" trackex "$archive" || fail "dSYM upload failed (SKIP_DSYM_UPLOAD=1 skips it)"
  fi

  app_dir="$archive/Products/Applications/Trackex.app"
  check_bundle "$app_dir" "$bundle" "$build" "$commit"
  check_bundle "$app_dir/Watch/TrackexWatch.app" "$watch_bundle" "$build" "$commit"

  cat >"$options" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>destination</key><string>export</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>method</key><string>app-store-connect</string>
  <key>signingStyle</key><string>automatic</string>
  <key>stripSwiftSymbols</key><true/>
  <key>teamID</key><string>$team</string>
  <key>uploadSymbols</key><true/>
</dict>
</plist>
EOF

  say "exporting"
  # Xcode's export runs rsync from PATH; keep Apple's so Homebrew's cannot break it.
  local xcodebuild_bin
  xcodebuild_bin="$(command -v xcodebuild)"
  PATH=/usr/bin:/bin:/usr/sbin:/sbin "$xcodebuild_bin" -exportArchive \
    -archivePath "$archive" -exportPath "$export_dir" -exportOptionsPlist "$options" \
    -authenticationKeyPath "$ASC_PRIVATE_KEY_PATH" \
    -authenticationKeyID "$ASC_KEY_ID" \
    -authenticationKeyIssuerID "$ASC_ISSUER_ID" \
    -allowProvisioningUpdates \
    || fail "xcodebuild -exportArchive failed"
  ipa="$(find "$export_dir" -maxdepth 1 -name '*.ipa' -print -quit)"
  [ -n "$ipa" ] || fail "export produced no .ipa in $export_dir"

  # The package that is uploaded carries the same identity, watch app included.
  /usr/bin/unzip -qq "$ipa" -d "$out/ipa" || fail "cannot unpack $ipa"
  check_bundle "$out/ipa/Payload/Trackex.app" "$bundle" "$build" "$commit"
  check_bundle "$out/ipa/Payload/Trackex.app/Watch/TrackexWatch.app" "$watch_bundle" "$build" "$commit"
  codesign -dvv "$out/ipa/Payload/Trackex.app" 2>&1 | grep "^TeamIdentifier=$team\$" >/dev/null \
    || fail "the exported app is not signed by team $team"

  say "uploading $ipa"
  local receipt build_id
  receipt="$(ascj builds upload --app "$app" --ipa "$ipa" --build-number "$build" --wait)"
  build_id="$(jq -r '[.. | objects | .buildId? // empty] | first // empty' <<<"$receipt" 2>/dev/null || true)"
  if [ -z "$build_id" ]; then
    build_id="$(ascj builds list --app "$app" --build-number "$build" --processing-state all \
      | jq -r '.data[0].id // empty')"
  fi
  [ -n "$build_id" ] || fail "build $build was uploaded but App Store Connect does not list it yet; add it to '$group_name' once it appears"

  say "adding build $build to the internal group '$group_name'"
  ascj builds add-groups --build-id "$build_id" --group "$group_id" >/dev/null
  local external
  external="$(ascj testflight groups list --build-id "$build_id" --external | jq -r '.groups // .data // [] | length')"
  [ "$external" = 0 ] || fail "build $build is in $external external group(s); remove it there"

  echo "build: $build commit: $commit"
}

# Local declarations the portal setup must match: background location, HealthKit
# on the phone and the App Group on the watch app and its widget.
check_local_capabilities() {
  local group="$1"
  plutil -extract UIBackgroundModes json -o - "$ROOT/App/iOS/Info.plist" 2>/dev/null | grep -q '"location"' \
    || fail "App/iOS/Info.plist lacks the location background mode"
  plutil -extract UIBackgroundModes json -o - "$ROOT/App/Watch/Info.plist" 2>/dev/null | grep -q '"location"' \
    || fail "App/Watch/Info.plist lacks the location background mode"
  # PlistBuddy, because plutil reads the dots in entitlement keys as key paths.
  [ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.healthkit' "$ROOT/App/iOS/Trackex.entitlements" 2>/dev/null)" = true ] \
    || fail "App/iOS/Trackex.entitlements lacks HealthKit"
  local f
  for f in App/Watch/TrackexWatch.entitlements App/WatchWidget/TrackexWatchWidget.entitlements; do
    /usr/libexec/PlistBuddy -c 'Print :com.apple.security.application-groups' "$ROOT/$f" 2>/dev/null \
      | grep -qxF "    $group" || fail "$f lacks the App Group $group"
  done
}

# bundle_resource <identifier>: the portal resource ID of a bundle ID, or empty.
bundle_resource() {
  ascj bundle-ids list --identifier "$1" \
    | jq -r --arg i "$1" '[.data[] | select(.attributes.identifier == $i) | .id] | first // empty'
}

# ensure_bundle <identifier> <name>: creates the bundle ID when missing; prints its resource ID.
ensure_bundle() {
  local rid
  rid="$(bundle_resource "$1")"
  if [ -z "$rid" ]; then
    say "creating bundle ID $1"
    rid="$(ascj bundle-ids create --identifier "$1" --name "$2" --platform IOS | jq -r '.data.id // empty')"
    [ -n "$rid" ] || fail "bundle ID $1 was not created"
  else
    say "bundle ID $1 exists"
  fi
  printf '%s' "$rid"
}

g_step() {
  cat >&2 <<EOF
G STEP: $1
  1. In a terminal: asc web auth login --apple-id <your Apple ID> --public-provider-id $(conf TEAM_ID)
  2. Then run: tools/release/testflight.sh setup
EOF
  exit 3
}

cmd_setup() {
  [ $# -eq 0 ] || usage
  local team bundle watch_bundle widget_bundle group name sku tf_group
  team="$(conf TEAM_ID)"
  bundle="$(conf BUNDLE_ID)"
  watch_bundle="$(conf WATCH_BUNDLE_ID)"
  widget_bundle="$(conf WIDGET_BUNDLE_ID)"
  group="$(conf APP_GROUP)"
  name="$(conf APP_NAME)"
  sku="$(conf APP_SKU)"
  tf_group="$(conf TESTFLIGHT_GROUP)"
  check_local_capabilities "$group"
  load_credentials

  # Public API: bundle IDs and HealthKit.
  local app_rid watch_rid widget_rid
  app_rid="$(ensure_bundle "$bundle" "$name")"
  watch_rid="$(ensure_bundle "$watch_bundle" "$name Watch")"
  widget_rid="$(ensure_bundle "$widget_bundle" "$name Watch Widget")"
  ascj bundle-ids capabilities add --bundle "$app_rid" --capability HEALTHKIT --if-exists skip >/dev/null
  say "HealthKit enabled on $bundle"

  # App Group and app record: Apple Account web session only.
  local web
  web="$(asc web auth status --output json 2>/dev/null | jq -r '.authenticated // false' 2>/dev/null || true)"
  [ "$web" = true ] || g_step "the App Group $group and the app record for $bundle need an Apple Account web session, which is not signed in."

  local groups group_rid
  groups="$(ascj web app-groups list --developer-team "$team" --paginate)"
  group_rid="$(jq -r --arg g "$group" '[.. | objects | select(has("id"))
      | select((.identifier // (.attributes | objects | .identifier) // "") == $g) | .id] | first // empty' <<<"$groups")"
  if [ -z "$group_rid" ]; then
    say "registering App Group $group"
    ascj web app-groups create --developer-team "$team" --name "$name Watch" --identifier "$group" --confirm >/dev/null
    groups="$(ascj web app-groups list --developer-team "$team" --paginate)"
    group_rid="$(jq -r --arg g "$group" '[.. | objects | select(has("id"))
        | select((.identifier // (.attributes | objects | .identifier) // "") == $g) | .id] | first // empty' <<<"$groups")"
    [ -n "$group_rid" ] || fail "App Group $group was not registered"
  fi
  ascj web app-groups assign --developer-team "$team" --group "$group_rid" --bundle-id "$watch_rid" --confirm >/dev/null
  ascj web app-groups assign --developer-team "$team" --group "$group_rid" --bundle-id "$widget_rid" --confirm >/dev/null
  say "App Group $group assigned to $watch_bundle and $widget_bundle"

  local app
  app="$(app_id "$bundle")"
  if [ -z "$app" ]; then
    say "creating the app record for $bundle"
    ascj web apps create --name "$name" --bundle-id "$bundle" --sku "$sku" --platform IOS \
      --if-exists skip --auto-rename=false >/dev/null
    app="$(app_id "$bundle")"
    [ -n "$app" ] || g_step "the app record for $bundle was not created (the name '$name' may be taken); create it in App Store Connect."
  fi

  local found
  found="$(ascj testflight groups list --app "$app" --paginate \
    | jq -r --arg n "$tf_group" '[.data[] | select(.attributes.name == $n)] | length')"
  if [ "$found" = 0 ]; then
    say "creating the internal TestFlight group '$tf_group'"
    ascj testflight groups create --app "$app" --name "$tf_group" --internal >/dev/null
  fi
  echo "setup: complete (app $app)"
}

[ $# -ge 1 ] || usage
command="$1"; shift
case "$command" in
  upload) cmd_upload "$@" ;;
  setup) cmd_setup "$@" ;;
  *) usage ;;
esac
