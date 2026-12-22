#!/usr/bin/env bash
# Generates the Xcode project and builds the iPhone app with its embedded Watch app (no signing), and compiles
# AppTests and AppUITests. Boots no simulator and runs no test.
set -euo pipefail
. "$(dirname "$0")/_common.sh"
. "$ROOT/scripts/package-resolved-guard.sh"

trackex_guard_package_resolved
xcodegen generate --quiet
xcodebuild build-for-testing -jobs 3 \
  -project Trackex.xcodeproj -scheme Trackex \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$BUILD_DIR/xcode" \
  -clonedSourcePackagesDirPath "$BUILD_DIR/xcode-packages" \
  CODE_SIGNING_ALLOWED=NO -quiet
