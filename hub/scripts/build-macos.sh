#!/usr/bin/env bash
# Builds 'Trackex Hub.app' (menu-bar app plus a universal, hardened trackex-hub) and its DMG.
#
#   hub/scripts/build-macos.sh [--identity <codesign identity>] [--out <dir>] [--no-dmg]
#   hub/scripts/build-macos.sh --dmg-from <app> [--identity <id>] [--out <dir>]
#
# Default identity "-" signs ad hoc (local use and tests). A Developer ID identity signs with a
# secure timestamp; hub/scripts/release-macos.sh drives that and notarises. Both executables get
# the hardened runtime. Output (default $CLEAN_DEV_BUILDS/trackex/macos): 'Trackex Hub.app',
# Trackex-Hub-<version>.dmg and, for an ad hoc build only, its .sha256 (a release checksum is
# written by release-macos.sh after the last check). Cargo output goes to $CARGO_TARGET_DIR, default
# $CLEAN_DEV_BUILDS/trackex/cargo. --dmg-from only packages (and signs) an existing app.
set -euo pipefail

die() { echo "build-macos: $*" >&2; exit 1; }

identity="-"
out=""
make_dmg=1
dmg_from=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --identity) [ "$#" -ge 2 ] && [ -n "$2" ] || die "--identity needs a value"; identity="$2"; shift 2 ;;
    --out) [ "$#" -ge 2 ] && [ -n "$2" ] || die "--out needs a directory"; out="$2"; shift 2 ;;
    --no-dmg) make_dmg=0; shift ;;
    --dmg-from) [ "$#" -ge 2 ] && [ -n "$2" ] || die "--dmg-from needs an app"; dmg_from="$2"; shift 2 ;;
    -h|--help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[ "$(uname -s)" = Darwin ] || die "macOS is required"
: "${CLEAN_DEV_BUILDS:?CLEAN_DEV_BUILDS is not set}"
for tool in cargo codesign ditto hdiutil iconutil lipo plutil shasum sips xcrun; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is required"
done

hub_dir="$(cd "$(dirname "$0")/.." && pwd)"
repo_dir="$(cd "$hub_dir/.." && pwd)"
app_src="$hub_dir/macos/TrackexHubApp/Sources"
packaging="$hub_dir/packaging/macos"
out="${out:-$CLEAN_DEV_BUILDS/trackex/macos}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
app_name="Trackex Hub.app"
service_identifier="com.magrathean.trackex.hub.service"

version="$(sed -n 's/^version = "\([^"]*\)"$/\1/p' "$hub_dir/Cargo.toml" | head -n 1)"
[ -n "$version" ] || die "cannot read the version from hub/Cargo.toml"
dmg="$out/Trackex-Hub-$version.dmg"

if [ "$identity" = "-" ]; then timestamp="--timestamp=none"; else timestamp="--timestamp"; fi

sign() { codesign --force --options runtime "$timestamp" --sign "$identity" "$@"; }

package_dmg() {
  local app="$1" stage
  [ -d "$app" ] && [ ! -L "$app" ] || die "no app at $app"
  stage="$(mktemp -d "$out/.dmg-stage.XXXXXX")"
  chmod 0755 "$stage"
  ditto "$app" "$stage/$app_name"
  ln -s /Applications "$stage/Applications"
  rm -f "$dmg" "$dmg.sha256"
  hdiutil create -quiet -volname "Trackex Hub" -srcfolder "$stage" -fs HFS+ -format UDZO -ov "$dmg"
  rm -rf "$stage"
  if [ "$identity" != "-" ]; then
    codesign --force "$timestamp" --sign "$identity" "$dmg"
  fi
  hdiutil verify -quiet "$dmg" || die "hdiutil verify failed for $dmg"
  # A Developer ID image is not final until it is notarised, stapled and assessed.
  if [ "$identity" = "-" ]; then
    (cd "$out" && shasum -a 256 "$(basename "$dmg")" > "$(basename "$dmg").sha256")
  fi
  echo "build-macos: $dmg"
}

if [ -n "$dmg_from" ]; then
  package_dmg "$dmg_from"
  exit 0
fi

# 1. The hub, for both architectures, joined into one universal binary.
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$CLEAN_DEV_BUILDS/trackex/cargo}"
export MACOSX_DEPLOYMENT_TARGET=13.0
jobs="${TRACKEX_CARGO_JOBS:-3}"
# The release toolchain, whatever the machine's default is.
toolchain="$(sed -n 's/^channel = "\([0-9.]*\)"$/\1/p' "$hub_dir/rust-toolchain.toml")"
[ -n "$toolchain" ] || die "cannot read the version from hub/rust-toolchain.toml"
export RUSTUP_TOOLCHAIN="$toolchain"
# A Mac's own toolchain has only its own architecture's standard library.
if command -v rustup >/dev/null 2>&1; then
  rustup target add aarch64-apple-darwin x86_64-apple-darwin >/dev/null 2>&1 \
    || die "Rust $toolchain or a target of it is missing; run: rustup toolchain install $toolchain --profile minimal \
--target aarch64-apple-darwin --target x86_64-apple-darwin"
fi
case "$(rustc --version 2>/dev/null)" in
  "rustc $toolchain "*) ;;
  *) die "Rust $toolchain is needed (hub/rust-toolchain.toml), not $(rustc --version 2>&1 | head -n 1)" ;;
esac
for target in aarch64-apple-darwin x86_64-apple-darwin; do
  cargo build -q -j "$jobs" --locked --release --manifest-path "$hub_dir/Cargo.toml" \
    --bin trackex-hub --target "$target"
done

work="$(mktemp -d "$out/.build.XXXXXX")"
trap 'rm -rf "$work"' EXIT
lipo -create -output "$work/trackex-hub" \
  "$CARGO_TARGET_DIR/aarch64-apple-darwin/release/trackex-hub" \
  "$CARGO_TARGET_DIR/x86_64-apple-darwin/release/trackex-hub"

# 2. The menu-bar app, both architectures.
sdk="$(xcrun --sdk macosx --show-sdk-path)"
for arch in arm64 x86_64; do
  xcrun --sdk macosx swiftc -O -swift-version 6 -sdk "$sdk" -target "$arch-apple-macos13.0" \
    -module-name TrackexHub -o "$work/app-$arch" "$app_src"/*.swift
done
lipo -create -output "$work/Trackex Hub" "$work/app-arm64" "$work/app-x86_64"

# 3. The icon, from the phone app's 1024-point icon.
icon_src="$repo_dir/App/iOS/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
iconset="$work/AppIcon.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$icon_src" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" "$icon_src" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns -o "$work/AppIcon.icns" "$iconset"

# 4. The bundle.
build="$(git -C "$repo_dir" rev-list --count HEAD 2>/dev/null || echo 1)"
commit="$(git -C "$repo_dir" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)"
if [ -n "$(git -C "$repo_dir" status --porcelain 2>/dev/null)" ]; then commit="$commit-dirty"; fi
app="$work/$app_name"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
sed -e "s/@VERSION@/$version/" -e "s/@BUILD@/$build/" -e "s/@COMMIT@/$commit/" \
  "$packaging/Info.plist" > "$app/Contents/Info.plist"
plutil -lint -s "$app/Contents/Info.plist" || die "Info.plist is invalid"
printf 'APPL????' > "$app/Contents/PkgInfo"
install -m 0755 "$work/Trackex Hub" "$app/Contents/MacOS/Trackex Hub"
install -m 0755 "$work/trackex-hub" "$app/Contents/MacOS/trackex-hub"
install -m 0644 "$work/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
install -m 0644 "$hub_dir/../LICENSE" "$app/Contents/Resources/LICENSE"
# The source offer and the third-party licences of every crate in the hub (release-hub.sh).
install -m 0644 "$repo_dir/NOTICE" "$app/Contents/Resources/NOTICE"
install -m 0644 "$repo_dir/docs/legal/hub-third-party-notices.md" \
  "$app/Contents/Resources/ThirdPartyNotices.md"
# Explicit modes: the build may run under umask 077, and a DMG keeps what it is given.
chmod -R u=rwX,go=rX "$app"

# 5. Sign inside out: the hub first (its own identifier), then the app.
sign --identifier "$service_identifier" "$app/Contents/MacOS/trackex-hub"
sign "$app"
codesign --verify --strict --deep "$app" || die "signature check failed"
for exe in "$app/Contents/MacOS/trackex-hub" "$app/Contents/MacOS/Trackex Hub"; do
  details="$(codesign -dv "$exe" 2>&1)"
  case "$details" in *"flags="*"runtime"*) ;; *) die "no hardened runtime on $exe" ;; esac
  case "$(lipo -archs "$exe")" in
    *arm64*x86_64*|*x86_64*arm64*) ;;
    *) die "$exe is not universal" ;;
  esac
done

rm -rf "${out:?}/$app_name"
mv "$app" "$out/$app_name"
echo "build-macos: $out/$app_name ($version, build $build, identity $identity)"

if [ "$make_dmg" -eq 1 ]; then
  package_dmg "$out/$app_name"
fi
