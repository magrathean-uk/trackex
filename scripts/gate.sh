#!/usr/bin/env bash
# The local gate: runs every step below, carries on past a failure and exits non-zero if any step failed. It is
# heavy: run one build at a time on a machine (docs/reference/build-from-source.md).
# It does not run these suites, so a pass says nothing about them:
# - AppTests and AppUITests: build-apps compiles both, tools/e2e/ui-test.sh runs them on a simulator
#   (AppTests with TRACKEX_UI_APP_TESTS=1);
# - the scripts that need a running hub: tools/e2e/e2e-upload.sh, tools/e2e/tests/run.sh and
#   hub/scripts/tests/check-backup.sh and smoke.sh;
# - the live modes of the hub packaging tests, scripts/tests/lint-design-test.sh, and the tests of the tools under
#   tools/release, tools/pilot, tools/contract and tools/provenance.
set -uo pipefail
. "$(dirname "$0")/_common.sh"

failed=()
step() {
  local name="$1"; shift
  echo "== $name"
  "$@" || failed+=("$name")
}
S="$ROOT/scripts"
step swift-test "$S/swift-test.sh"
step build-apps "$S/build-apps.sh"
step lint "$S/lint.sh"
step lint-design "$S/lint-design.sh"
step audit-deps "$S/audit-deps.sh"
step gitleaks gitleaks dir . --config .gitleaks.toml --no-banner --redact
step history-secrets "$S/check-history-secrets.sh"
step provenance python3 -I tools/provenance/check.py
step contract python3 -I tools/contract/check.py
# App Store readiness (B8, replacing the B6.5 plist step): Info.plist keys and purpose strings, privacy manifests
# against the code's required-reason APIs, version, release-safe entitlements and docs/appstore.
step appstore "$S/check-appstore-readiness.sh"
# After swift-test, which resolves the SwiftPM checkouts the app inventory is read from.
step legal python3 -I scripts/generate-third-party-legal.py --check
step legal-test python3 -I -B -m unittest discover -s scripts/tests -p 'test_*.py'
# The end-to-end scripts against stand-ins (no simulator, no hub), and the day check's database route.
E="$ROOT/tools/e2e/tests"
step e2e-ui-test-static bash "$E/ui-test-static.sh"
step e2e-watch-shots-static "$E/watch-shots-static.sh"
step e2e-day-check-db python3 -I -B "$E/test_day_check_db.py"
# The hub's own checks, as the hub-test and hub-clippy lanes run them on Linux.
hub_target="$BUILD_DIR/hub-target"
step hub-test env CARGO_TARGET_DIR="$hub_target" cargo test --locked --manifest-path hub/Cargo.toml
step hub-clippy env CARGO_TARGET_DIR="$hub_target" \
  cargo clippy --locked --all-targets --manifest-path hub/Cargo.toml -- -D warnings
# The Mac hub's menu and pairing logic, a Swift package of its own that swift-test does not reach.
step hub-logic swift test --jobs 3 --package-path hub/macos/HubLogic --scratch-path "$BUILD_DIR/hub-logic"
# Hub packaging: the release script and the package tests in their static modes (no containers);
# macos-package.sh builds the app and DMG but skips the live LaunchAgent run.
H="$ROOT/hub/scripts/tests"
step hub-service "$H/service.sh"
step hub-release "$H/release.sh"
step hub-wheels "$H/wheels.sh"
step hub-deb "$H/deb.sh"
step hub-docker "$H/docker.sh"
step hub-macos-package env TRACKEX_MACOS_LIVE=0 "$H/macos-package.sh"

if [ ${#failed[@]} -gt 0 ]; then
  echo "GATE FAILED: ${failed[*]}" >&2
  exit 1
fi
echo "GATE PASSED (not run: AppTests, AppUITests and the scripts that need a running hub)"
