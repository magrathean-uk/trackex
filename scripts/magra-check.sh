#!/usr/bin/env bash
# Usage: MAGRA_KIT=<kit checkout> scripts/magra-check.sh
# Runs the magra kit's brand checker over the repository and fails on any finding in the live app (App/,
# Sources/, Tests/, AppTests/, AppUITests/, apple/, magra.config.json). The checker cannot be scoped from
# outside the kit, so three groups are reported but out of scope: the archived HTML mockups
# (docs/design/mockups/), the hub (hub/, including its macOS menu-bar app, which follows the macOS menu
# convention of an ellipsis on items that open a window), and the checker's `starter-files` layout rule, which
# expects the starter at the repository root because the root holds the app's own project.yml (adopt keeps the
# starter, unshipped, under apple/). MAGRA_KIT names a checkout of the kit, which is not public: only the maintainer
# can run this. scripts/check-magra-lock.py, in the gate, needs no kit and checks that the copies are unedited.
set -euo pipefail
cd "$(dirname "$0")/.."
kit="${MAGRA_KIT:-}"
[ -n "$kit" ] || { echo "error: set MAGRA_KIT to a checkout of the magra kit" >&2; exit 2; }
[ -x "$kit/scripts/check" ] || { echo "FAIL: no magra kit at $kit" >&2; exit 1; }
out="$(mktemp)"
trap 'rm -f "$out"' EXIT
# The checker exits 0 when clean and 1 on findings, and sums up in a `check:` line. Any other status, or no such
# line (a Python traceback also exits 1), means it did not finish.
status=0
"$kit/scripts/check" . >"$out" 2>&1 || status=$?
summary="$(grep -E '^check:' "$out" || true)"
if [ "$status" -gt 1 ] || [ -z "$summary" ]; then
  tail -n 20 "$out" >&2
  echo "FAIL: the kit's checker did not finish (exit $status)" >&2
  exit 1
fi
scope='^(docs/design/mockups/|hub/)|magra\.config\.json:1: starter-files: apple surface: `Sources/'
live="$(grep -E '^[^ ]+:[0-9]+: ' "$out" | grep -vE "$scope" || true)"
echo "kit: $summary"
echo "out of scope: $(grep -cE '^docs/design/mockups/' "$out" || true) archived mockup, $(grep -cE '^hub/' "$out" || true) hub, $(grep -cE 'starter-files: apple surface: `Sources/' "$out" || true) starter-layout findings"
if [ -n "$live" ]; then
  echo "$live"
  echo "FAIL: magra findings in the live app" >&2
  exit 1
fi
echo "ok - no magra findings in the live app"
