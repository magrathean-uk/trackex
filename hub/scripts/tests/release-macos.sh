#!/usr/bin/env bash
# Tests hub/scripts/release-macos.sh, the checksum of hub/scripts/build-macos.sh and the cleanup of
# tests/macos-package.sh with stub tools only: no build, signing, notary service or launchd (fast).
# - missing or wrong identity and a missing notary profile fail before any build;
# - a rejected app or DMG, a failed staple, validation or Gatekeeper check leave no release checksum,
#   not even one from an earlier run; success writes one that matches the final DMG;
# - build-macos.sh --dmg-from writes a checksum for an ad hoc image only;
# - macos-package.sh, skipped or failing early, never calls launchctl.
set -euo pipefail

hub_dir="$(cd "$(dirname "$0")/../.." && pwd)"
release="$hub_dir/scripts/release-macos.sh"
work="$(mktemp -d "${TMPDIR:-/tmp}/trackex-release-macos-test.XXXXXX")"
work="$(cd "$work" && pwd -P)"
trap 'rm -rf "$work"' EXIT
version="$(sed -n 's/^version = "\([^"]*\)"$/\1/p' "$hub_dir/Cargo.toml" | head -n 1)"
pass=0
ok() { echo "ok - $1"; pass=$((pass + 1)); }
die() { echo "not ok - $1" >&2; exit 1; }
expect_fail() {
  local name="$1" pattern="$2"; shift 2
  local text
  if text="$("$@" 2>&1)"; then die "$name succeeded: $text"; fi
  grep -q -- "$pattern" <<<"$text" || die "$name: no \"$pattern\" in: $text"
  ok "$name fails ($pattern)"
}

stubs="$work/stubs"
mkdir -p "$stubs"
calls="$work/calls"
cat >"$stubs/uname" <<'STUB'
#!/bin/sh
echo Darwin
STUB
cat >"$stubs/security" <<'STUB'
#!/bin/sh
printf '%s\n' "$STUB_IDENTITIES"
STUB
# STUB_FAIL names the one step that fails.
cat >"$stubs/xcrun" <<'STUB'
#!/bin/sh
echo "xcrun $*" >>"$STUB_CALLS"
case "$1 $2" in
  "notarytool history") exit "${STUB_HISTORY_RC:-0}" ;;
  "notarytool submit")
    status=Accepted
    case "${STUB_FAIL:-} $3" in "notarise-app "*.zip|"notarise-dmg "*.dmg) status=Invalid ;; esac
    printf '{"id":"0000-test","status":"%s","message":"stub"}\n' "$status" ;;
  "notarytool log") echo "stub notary log" ;;
  "stapler staple")
    case "${STUB_FAIL:-} $3" in "staple-app "*.app|"staple-dmg "*.dmg) exit 1 ;; esac
    case "$3" in *.dmg) echo ticket >>"$3" ;; esac ;;
  "stapler validate") [ "${STUB_FAIL:-}" != validate ] ;;
  *) echo "unexpected xcrun $*" >&2; exit 1 ;;
esac
STUB
cat >"$stubs/spctl" <<'STUB'
#!/bin/sh
echo "spctl $*" >>"$STUB_CALLS"
case "${STUB_FAIL:-} $*" in "assess-app "*"-t exec"*|"assess-dmg "*"-t open"*) exit 3 ;; esac
STUB
# The build: a stand-in app; packaging is left to the real build-macos.sh, over stub tools.
cat >"$stubs/build" <<'STUB'
#!/bin/sh
echo "build $*" >>"$STUB_CALLS"
case " $* " in *" --dmg-from "*) exec "$STUB_REAL_BUILD" "$@" ;; esac
while [ "$#" -gt 0 ]; do case "$1" in --out) out="$2"; shift 2 ;; *) shift ;; esac; done
mkdir -p "$out/Trackex Hub.app/Contents"
STUB
cat >"$stubs/hdiutil" <<'STUB'
#!/bin/sh
[ "$1" = create ] || exit 0
for last in "$@"; do :; done
echo dmg >"$last"
STUB
for tool in cargo codesign ditto iconutil lipo plutil sips launchctl; do
  # shellcheck disable=SC2016 # the stub expands these, not this script
  printf '#!/bin/sh\necho "%s $*" >>"$STUB_CALLS"\n' "$tool" >"$stubs/$tool"
done
chmod +x "$stubs"/*

dev_id="Developer ID Application: Test Person (ABCDE12345)"
dmg="$work/rel/Trackex-Hub-$version.dmg"
# A checksum of an earlier run is already there: no failed run may leave it.
run_release() {
  rm -rf "$work/rel" && mkdir -p "$work/rel" && echo stale >"$dmg.sha256" && : >"$calls"
  env -u TRACKEX_DEVELOPER_ID -u TRACKEX_NOTARY_PROFILE PATH="$stubs:$PATH" STUB_CALLS="$calls" \
    CLEAN_DEV_BUILDS="$work/builds" STUB_REAL_BUILD="$hub_dir/scripts/build-macos.sh" \
    TRACKEX_MACOS_BUILD_SCRIPT="$stubs/build" "$@" "$release" --out "$work/rel"
}

# --- Credentials ---------------------------------------------------------------------------
expect_fail "release without a Developer ID" "no Developer ID Application identity" \
  run_release STUB_IDENTITIES='  1) AAAA "Apple Development: Someone (ZZZZZ99999)"'
[ ! -s "$calls" ] || die "release built or notarised without an identity: $(cat "$calls")"
expect_fail "release with a non-Developer ID identity" "is not a Developer ID Application identity" \
  run_release STUB_IDENTITIES='  1) AAAA "Apple Development: Someone (ZZZZZ99999)"' \
  TRACKEX_DEVELOPER_ID="Apple Development: Someone (ZZZZZ99999)"
expect_fail "release with an identity not in the keychain" "not in the keychain" \
  run_release STUB_IDENTITIES="  1) AAAA \"$dev_id\"" \
  TRACKEX_DEVELOPER_ID="Developer ID Application: Other (QQQQQ11111)"
expect_fail "release with two Developer IDs and no choice" "several Developer ID" \
  run_release STUB_IDENTITIES="  1) AAAA \"$dev_id\"
  2) BBBB \"Developer ID Application: Other (QQQQQ11111)\""
expect_fail "release without a notary profile" "notary profile \"trackex-notary\" is missing" \
  run_release STUB_IDENTITIES="  1) AAAA \"$dev_id\"" STUB_HISTORY_RC=1
! grep -q '^build' "$calls" || die "release built without a notary profile"

# --- A failure after the build leaves no release checksum ------------------------------------
refused() { # <STUB_FAIL> <message> [made-dmg]
  expect_fail "release failing at $1" "$2" run_release STUB_IDENTITIES="  1) AAAA \"$dev_id\"" STUB_FAIL="$1"
  [ ! -e "$dmg.sha256" ] || die "a release checksum is left after failing at $1"
  [ -z "${3:-}" ] || [ -f "$dmg" ] || die "$1: the run did not get as far as the DMG"
}
refused notarise-app 'ended as "Invalid"'
grep -q "notarytool log 0000-test" "$calls" || die "rejected notarisation did not fetch the log"
refused staple-app "stapling the app failed"
refused notarise-dmg 'ended as "Invalid"' made-dmg
refused staple-dmg "stapling the DMG failed" made-dmg
refused validate "ticket does not validate" made-dmg
refused assess-app "Gatekeeper rejects the app" made-dmg
refused assess-dmg "Gatekeeper rejects the DMG" made-dmg

# --- Success -------------------------------------------------------------------------------
run_release STUB_IDENTITIES="  1) AAAA \"$dev_id\"" >"$work/release.log" 2>&1 \
  || { cat "$work/release.log" >&2; die "release happy path failed"; }
grep -Fq "build --identity $dev_id --out $work/rel --no-dmg" "$calls" || die "app not built with the Developer ID"
grep -Fq "build --identity $dev_id --out $work/rel --dmg-from $work/rel/Trackex Hub.app" "$calls" \
  || die "DMG not packaged with the Developer ID"
[ "$(grep -c "notarytool submit" "$calls")" = 2 ] || die "expected two notarisations"
grep -q "notarytool submit .*Trackex-Hub-notarise.zip --keychain-profile trackex-notary --wait" "$calls" \
  || die "app not notarised"
grep -q "notarytool submit .*Trackex-Hub-$version.dmg --keychain-profile trackex-notary --wait" "$calls" \
  || die "DMG not notarised"
grep -q "stapler staple .*Trackex Hub.app" "$calls" || die "app not stapled"
grep -q "stapler staple .*Trackex-Hub-$version.dmg" "$calls" || die "DMG not stapled"
grep -q "stapler validate" "$calls" || die "DMG ticket not validated"
grep -q "spctl -a -vv -t exec .*Trackex Hub.app" "$calls" || die "no Gatekeeper check of the app"
grep -q "spctl -a -vv -t open --context context:primary-signature .*\.dmg" "$calls" || die "no Gatekeeper check of the DMG"
(cd "$work/rel" && shasum -a 256 -c "Trackex-Hub-$version.dmg.sha256" >/dev/null) || die "release checksum"
[ ! -e "$work/rel/.Trackex-Hub-notarise.zip" ] || die "notarisation zip left behind"
ok "release happy path: Developer ID build, app and DMG notarised and stapled, Gatekeeper, checksum"

# --- build-macos.sh checksum ---------------------------------------------------------------
package() { # <identity>
  rm -rf "$work/pkg" && mkdir -p "$work/pkg/Trackex Hub.app"
  env PATH="$stubs:$PATH" STUB_CALLS="$calls" CLEAN_DEV_BUILDS="$work/builds" \
    "$hub_dir/scripts/build-macos.sh" --identity "$1" --out "$work/pkg" \
    --dmg-from "$work/pkg/Trackex Hub.app" >"$work/pkg.log" 2>&1 || die "packaging: $(cat "$work/pkg.log")"
}
package -
(cd "$work/pkg" && shasum -a 256 -c "Trackex-Hub-$version.dmg.sha256" >/dev/null) || die "ad hoc checksum"
package "$dev_id"
[ ! -e "$work/pkg/Trackex-Hub-$version.dmg.sha256" ] || die "packaging wrote a release checksum"
ok "build-macos writes a checksum for an ad hoc DMG and none for a Developer ID one"

# --- macos-package.sh leaves launchd alone -------------------------------------------------
# A copy of the test beside stub scripts, so that it stops at its build step.
tree="$work/tree/hub"
mkdir -p "$tree/scripts/tests"
cp "$hub_dir/scripts/tests/macos-package.sh" "$tree/scripts/tests/"
cat >"$tree/scripts/build-macos.sh" <<'STUB'
#!/bin/sh
[ "${1:-}" != --bogus ] || { echo "unknown argument" >&2; exit 1; }
[ -n "${CLEAN_DEV_BUILDS:-}" ] || { echo "CLEAN_DEV_BUILDS is not set" >&2; exit 1; }
echo "stub build failure" >&2
exit 1
STUB
printf '#!/bin/sh\necho "unknown argument" >&2\nexit 1\n' >"$tree/scripts/release-macos.sh"
chmod +x "$tree/scripts/"*.sh "$tree/scripts/tests/macos-package.sh"
for live in 0 1; do
  : >"$calls"
  expect_fail "macos-package with a failing build (live=$live)" "stub build failure" \
    env PATH="$stubs:$PATH" STUB_CALLS="$calls" CLEAN_DEV_BUILDS="$work/builds" TRACKEX_MACOS_LIVE="$live" \
    "$tree/scripts/tests/macos-package.sh"
  ! grep -q '^launchctl' "$calls" || die "an early failure called launchctl: $(cat "$calls")"
done
ok "macos-package: an early failure calls no launchctl"

echo "release-macos: $pass checks passed"
