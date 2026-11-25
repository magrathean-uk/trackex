#!/usr/bin/env bash
# The whole local gate. Run it through hostload.sh (app builds are heavy). Stops reporting
# nothing: every step runs and the exit code is non-zero if any failed.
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
# Hub packaging: the release script and the package tests in their static modes (no containers);
# macos-package.sh builds the app and DMG but skips the live LaunchAgent run.
H="$ROOT/hub/scripts/tests"
step hub-release "$H/release.sh"
step hub-wheels "$H/wheels.sh"
step hub-deb "$H/deb.sh"
step hub-docker "$H/docker.sh"
step hub-macos-package env TRACKEX_MACOS_LIVE=0 "$H/macos-package.sh"

if [ ${#failed[@]} -gt 0 ]; then
  echo "GATE FAILED: ${failed[*]}" >&2
  exit 1
fi
echo "GATE PASSED"
