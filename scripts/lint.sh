#!/usr/bin/env bash
# swiftlint strict, cargo fmt check, and markdown files free of em dashes.
set -euo pipefail
. "$(dirname "$0")/_common.sh"

rc=0
swiftlint lint --strict --quiet || rc=1
(cd hub && cargo fmt --check) || rc=1

# Em dash is U+2014; build it from bytes so this file stays free of it.
dash="$(printf '\xe2\x80\x94')"
hits="$(git ls-files -co --exclude-standard -- '*.md' ':!:.plan' | while read -r f; do
  [ -f "$f" ] && grep -Hn -- "$dash" "$f" || true
done)"
if [ -n "$hits" ]; then
  echo "$hits" >&2
  echo "FAIL: em dash in markdown (use a hyphen)" >&2
  rc=1
fi
exit $rc
