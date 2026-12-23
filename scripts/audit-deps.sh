#!/usr/bin/env bash
# cargo audit for the hub's lock file and the two of its fuzz builds, where a yanked crate fails as an advisory does;
# cargo deny licences for the hub; every Package.resolved pin must be an exact version
# and free of published advisories (OSV; TRACKEX_AUDIT_OFFLINE=1 skips that lookup with a warning).
set -euo pipefail
. "$(dirname "$0")/_common.sh"

rc=0
# cargo audit only warns about a yanked crate unless told otherwise, so a withdrawn release would ship unnoticed.
for lock in hub/Cargo.lock hub/fuzz/Cargo.lock hub/fuzz/afl/Cargo.lock; do
  echo "$lock"
  cargo audit --deny yanked --file "$lock" || { echo "FAIL: cargo audit for $lock" >&2; rc=1; }
done
(cd hub && cargo deny check licenses) || { echo "FAIL: hub licence policy (hub/deny.toml)" >&2; rc=1; }

# Read the list first: a failing git inside a process substitution would pass as "no pins, no findings".
resolved="$(git ls-files -co --exclude-standard -- 'Package.resolved' '*/Package.resolved')" \
  || fail "git cannot list the Package.resolved files (is $ROOT a Git checkout?)"
[ -n "$resolved" ] || fail "no Package.resolved found to check"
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
done <<<"$resolved"

# Package.swift must not declare a branch, revision or range dependency, however the call is split over lines.
python3 -I scripts/audit-package-ranges.py Package.swift || {
  echo "FAIL: Package.swift has a non-exact dependency" >&2; rc=1
}
# Advisory scan of the pinned Swift dependencies.
while IFS= read -r f; do
  python3 -I scripts/audit-swift-advisories.py "$f" || { echo "FAIL: Swift advisory check for $f" >&2; rc=1; }
done <<<"$resolved"
# The app target also links packages only Xcode resolves (sentry-cocoa, through Packages/magrathean-telemetry); the
# root Package.resolved belongs to Package.swift alone and does not list them. Their pins are in the workspace state
# scripts/build-apps.sh leaves behind, the same place scripts/generate-third-party-legal.py reads them from.
state="$BUILD_DIR/xcode-packages/workspace-state.json"
if [ -f "$state" ]; then
  xcode_pins=()
  while IFS= read -r pin; do xcode_pins+=(--pin "$pin"); done < <(python3 -I - "$state" <<'PY'
import json, sys
for d in json.load(open(sys.argv[1])).get("object", {}).get("dependencies", []):
    ref, ck = d.get("packageRef") or {}, (d.get("state") or {}).get("checkoutState") or {}
    if ref.get("kind") in (None, "remoteSourceControl") and ref.get("location") and ck.get("version"):
        print(f"{ref['location']}={ck['version']}")
PY
  )
  if [ "${#xcode_pins[@]}" -gt 0 ]; then
    python3 -I scripts/audit-swift-advisories.py "${xcode_pins[@]}" \
      || { echo "FAIL: Swift advisory check for the packages Xcode resolved" >&2; rc=1; }
  fi
else
  echo "note: $state is absent, so the packages only Xcode resolves (sentry-cocoa) are not checked; run scripts/build-apps.sh first" >&2
fi
exit $rc
