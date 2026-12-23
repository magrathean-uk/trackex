#!/usr/bin/env bash
# Usage: scripts/build-apps.sh [--release]
# Generates the Xcode project and builds the iPhone app with its embedded Watch app (no signing), and compiles
# AppTests and AppUITests. Boots no simulator and runs no test.
# --release builds the Release configuration for a generic iPhone instead, as an archive does. The default build is
# Debug for the simulator, so code that needs a Debug-only symbol, or fails only with the device SDK, passes it: run
# --release before an archive. The gate does not.
set -euo pipefail
. "$(dirname "$0")/_common.sh"
. "$ROOT/scripts/package-resolved-guard.sh"

release=0
case "${1:-}" in
  "") ;;
  --release) release=1 ;;
  *) echo "usage: scripts/build-apps.sh [--release]" >&2; exit 2 ;;
esac
[ $# -le 1 ] || { echo "usage: scripts/build-apps.sh [--release]" >&2; exit 2; }

trackex_guard_package_resolved
xcodegen generate --quiet
if [ "$release" = 1 ]; then
  xcodebuild build -jobs 3 \
    -project Trackex.xcodeproj -scheme Trackex -configuration Release \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$BUILD_DIR/xcode-release" \
    -clonedSourcePackagesDirPath "$BUILD_DIR/xcode-packages" \
    CODE_SIGNING_ALLOWED=NO -quiet
else
  xcodebuild build-for-testing -jobs 3 \
    -project Trackex.xcodeproj -scheme Trackex \
    -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$BUILD_DIR/xcode" \
    -clonedSourcePackagesDirPath "$BUILD_DIR/xcode-packages" \
    CODE_SIGNING_ALLOWED=NO -quiet
fi
