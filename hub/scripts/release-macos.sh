#!/usr/bin/env bash
# Release build of the Mac hub: Developer ID signature, notarisation, stapling and a checksum.
#
#   hub/scripts/release-macos.sh [--identity "Developer ID Application: Name (TEAMID)"]
#                                [--notary-profile <keychain profile>] [--out <dir>]
#
# Identity: --identity, else $TRACKEX_DEVELOPER_ID, else the one Developer ID Application identity
# in the keychain. Notary profile: --notary-profile, else $TRACKEX_NOTARY_PROFILE, else
# "trackex-notary" (create it once with `xcrun notarytool store-credentials`). Every credential is
# checked before anything is built; a missing one fails with what to do.
# Steps: build and sign the app (hub/scripts/build-macos.sh), notarise and staple the app, package
# and sign the DMG, notarise and staple the DMG, Gatekeeper-check both, write the .sha256.
# Output: $CLEAN_DEV_BUILDS/trackex/macos-release unless --out is given.
set -euo pipefail

die() { echo "release-macos: $*" >&2; exit 1; }

identity="${TRACKEX_DEVELOPER_ID:-}"
profile="${TRACKEX_NOTARY_PROFILE:-trackex-notary}"
out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --identity) [ "$#" -ge 2 ] && [ -n "$2" ] || die "--identity needs a value"; identity="$2"; shift 2 ;;
    --notary-profile) [ "$#" -ge 2 ] && [ -n "$2" ] || die "--notary-profile needs a value"; profile="$2"; shift 2 ;;
    --out) [ "$#" -ge 2 ] && [ -n "$2" ] || die "--out needs a directory"; out="$2"; shift 2 ;;
    -h|--help) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[ "$(uname -s)" = Darwin ] || die "macOS is required"
: "${CLEAN_DEV_BUILDS:?CLEAN_DEV_BUILDS is not set}"
for tool in codesign ditto security shasum spctl xcrun; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is required"
done
script_dir="$(cd "$(dirname "$0")" && pwd)"
# Test seam: the package test swaps the build for a stub; a release never sets it.
build_script="${TRACKEX_MACOS_BUILD_SCRIPT:-$script_dir/build-macos.sh}"
out="${out:-$CLEAN_DEV_BUILDS/trackex/macos-release}"
version="$(sed -n 's/^version = "\([^"]*\)"$/\1/p' "$script_dir/../Cargo.toml" | head -n 1)"
[ -n "$version" ] || die "cannot read the version from hub/Cargo.toml"

# 1. Credentials, before any build.
identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
developer_ids="$(printf '%s\n' "$identities" | sed -n 's/^.*"\(Developer ID Application: [^"]*\)".*$/\1/p' | sort -u)"
if [ -z "$identity" ]; then
  count="$(printf '%s' "$developer_ids" | grep -c . || true)"
  if [ "$count" -eq 0 ]; then
    die "no Developer ID Application identity in the keychain. Create one (Xcode > Settings > Accounts > \
Manage Certificates > + > Developer ID Application, or developer.apple.com), then run this again."
  fi
  [ "$count" -eq 1 ] || die "several Developer ID Application identities; choose one with --identity:
$developer_ids"
  identity="$developer_ids"
fi
case "$identity" in
  "Developer ID Application: "*" ("??????????")") ;;
  *) die "\"$identity\" is not a Developer ID Application identity (\"Developer ID Application: Name (TEAMID)\")" ;;
esac
printf '%s\n' "$developer_ids" | grep -Fxq -- "$identity" \
  || die "the identity \"$identity\" is not in the keychain (or its certificate is not valid)"
xcrun notarytool history --keychain-profile "$profile" --output-format json >/dev/null 2>&1 \
  || die "notary profile \"$profile\" is missing or cannot sign in. Store it once with:
  xcrun notarytool store-credentials $profile --apple-id <Apple ID> --team-id <TEAMID>
(an app-specific password, or --key/--key-id/--issuer for an App Store Connect API key), or pass --notary-profile."

# Submits a file, waits, and fails with the notary log unless it was accepted.
notarise() {
  local file="$1" result status id
  echo "release-macos: notarising $(basename "$file")"
  result="$(xcrun notarytool submit "$file" --keychain-profile "$profile" --wait --output-format json)" \
    || die "notarytool submit failed for $file"
  status="$(printf '%s' "$result" | sed -n 's/.*"status" *: *"\([^"]*\)".*/\1/p')"
  id="$(printf '%s' "$result" | sed -n 's/.*"id" *: *"\([^"]*\)".*/\1/p')"
  if [ "$status" != "Accepted" ]; then
    [ -z "$id" ] || xcrun notarytool log "$id" --keychain-profile "$profile" >&2 || true
    die "notarisation of $(basename "$file") ended as \"${status:-unknown}\""
  fi
}

# 2. Build and sign the app, then notarise and staple it (offline first launch works).
mkdir -p "$out"
out="$(cd "$out" && pwd)"
dmg="$out/Trackex-Hub-$version.dmg"
# No checksum of an earlier run may sit beside what this run leaves behind if it fails.
rm -f "$dmg.sha256"
"$build_script" --identity "$identity" --out "$out" --no-dmg
app="$out/Trackex Hub.app"
[ -d "$app" ] || die "the build left no app at $app"
zip="$out/.Trackex-Hub-notarise.zip"
rm -f "$zip"
ditto -c -k --keepParent "$app" "$zip"
notarise "$zip"
rm -f "$zip"
xcrun stapler staple "$app" || die "stapling the app failed"

# 3. Package, sign, notarise and staple the DMG.
"$build_script" --identity "$identity" --out "$out" --dmg-from "$app"
[ -f "$dmg" ] || die "the build left no DMG in $out"
notarise "$dmg"
xcrun stapler staple "$dmg" || die "stapling the DMG failed"
xcrun stapler validate "$dmg" || die "the DMG's ticket does not validate"

# 4. Gatekeeper, as a downloaded copy would be judged; then the checksum of the final DMG.
spctl -a -vv -t exec "$app" || die "Gatekeeper rejects the app"
# A DMG is judged by its own signature and ticket (`-t install` is meant for installer packages).
spctl -a -vv -t open --context context:primary-signature "$dmg" || die "Gatekeeper rejects the DMG"
sum="$(cd "$out" && shasum -a 256 "$(basename "$dmg")")" || die "cannot checksum the DMG"
printf '%s\n' "$sum" > "$dmg.sha256"
echo "release-macos: $dmg"
cat "$dmg.sha256"
