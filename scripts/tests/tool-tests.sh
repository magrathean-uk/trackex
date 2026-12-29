#!/usr/bin/env bash
# Runs the fast tests of the project's own tools: the release scripts against stubs, the contract checker with its
# history fixtures, the provenance checker, the pilot report, the design lint and the
# guard of Package.resolved. Builds nothing and reaches no hub, device or network. The release tests need macOS
# (plutil, PlistBuddy). Carries on past a failure, exit 1 on any.
set -uo pipefail
. "$(dirname "$0")/../_common.sh"

rc=0
run() {
  local name="$1"; shift
  echo "-- $name"
  "$@" || { echo "FAIL: $name" >&2; rc=1; }
}
for tool in contract provenance pilot; do
  run "$tool" python3 -I -B -m unittest discover -s "tools/$tool" -p 'test_*.py'
done
run lint-design bash scripts/tests/lint-design-test.sh
run package-resolved-guard bash scripts/tests/package-resolved-guard-test.sh
run release bash tools/release/tests/run.sh
exit "$rc"
