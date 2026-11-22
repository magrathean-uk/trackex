#!/usr/bin/env bash
# Generates the Xcode project and builds the iPhone app with its embedded Watch app (no signing).
set -euo pipefail
. "$(dirname "$0")/_common.sh"

xcodegen generate --quiet
xcodebuild build -jobs 3 \
  -project Trackex.xcodeproj -scheme Trackex \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$BUILD_DIR/xcode" \
  -clonedSourcePackagesDirPath "$BUILD_DIR/xcode-packages" \
  CODE_SIGNING_ALLOWED=NO -quiet
