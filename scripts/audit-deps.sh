#!/usr/bin/env bash
# cargo audit and cargo deny licences for the hub; every Package.resolved pin must be an exact version
# and free of published advisories (OSV; TRACKEX_AUDIT_OFFLINE=1 skips that lookup with a warning).
set -euo pipefail
. "$(dirname "$0")/_common.sh"

rc=0
(cd hub && cargo audit) || rc=1
(cd hub && cargo deny check licenses) || { echo "FAIL: hub licence policy (hub/deny.toml)" >&2; rc=1; }

while IFS= read -r f; do
  [ -f "$f" ] || continue
  if ! python3 -I - "$f" <<'PY'
import json, re, sys
bad = []
for pin in json.load(open(sys.argv[1]))["pins"]:
    st = pin.get("state", {})
    v = st.get("version", "")
    if "branch" in st or not re.fullmatch(r"\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?", v):
        bad.append(pin["identity"])
if bad:
    print("not an exact version: " + ", ".join(bad), file=sys.stderr)
    sys.exit(1)
PY
  then echo "FAIL: $f has a non-exact pin" >&2; rc=1; fi
done < <(git ls-files -co --exclude-standard -- 'Package.resolved' '*/Package.resolved')

# Package.swift must not declare a branch, revision or range dependency.
if grep -nE '\.package\(.*(branch:|revision:|from:|\.\.\.|\.\.<|upToNextMajor|upToNextMinor)' Package.swift; then
  echo "FAIL: Package.swift has a non-exact dependency" >&2; rc=1
fi
# Advisory scan of the pinned Swift dependencies.
while IFS= read -r f; do
  python3 -I scripts/audit-swift-advisories.py "$f" || { echo "FAIL: Swift advisory check for $f" >&2; rc=1; }
done < <(git ls-files -co --exclude-standard -- 'Package.resolved' '*/Package.resolved')
exit $rc
