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
step provenance python3 -I tools/provenance/check.py
step contract python3 -I tools/contract/check.py
# The iPhone app's Info.plist keys App Review and the Local Network prompt need (B6.5).
plist_keys() {
  local plist="$ROOT/App/iOS/Info.plist"
  plutil -extract NSLocalNetworkUsageDescription raw -o - "$plist" >/dev/null 2>&1 \
    && [ "$(plutil -extract ITSAppUsesNonExemptEncryption raw -o - "$plist" 2>/dev/null)" = "false" ] \
    || { echo "App/iOS/Info.plist needs NSLocalNetworkUsageDescription and ITSAppUsesNonExemptEncryption = false" >&2; return 1; }
}
step plist plist_keys
# After swift-test, which resolves the SwiftPM checkouts the app inventory is read from.
step legal python3 -I scripts/generate-third-party-legal.py --check
step legal-test python3 -I -B -m unittest discover -s scripts/tests -p 'test_*.py'

if [ ${#failed[@]} -gt 0 ]; then
  echo "GATE FAILED: ${failed[*]}" >&2
  exit 1
fi
echo "GATE PASSED"
