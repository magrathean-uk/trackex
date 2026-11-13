#!/usr/bin/env bash
# Runs every release tool test with stubbed external commands (gh, asc,
# op-cached, xcodegen, xcodebuild, codesign, xcrun devicectl); nothing reaches
# GitHub, Apple or a device.
# Run: bash tools/release/tests/run.sh
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
rc=0
for suite in check-remote-test.sh testflight-test.sh install-device-test.sh; do
  echo "== $suite"
  bash "$here/$suite" || rc=1
done
[ "$rc" -eq 0 ] && echo "release tests: all suites passed" || echo "release tests: a suite failed"
exit "$rc"
