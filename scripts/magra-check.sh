#!/usr/bin/env bash
# Usage: scripts/magra-check.sh
# Runs the magra kit's brand checker over the repository and fails on any finding in the live app (App/,
# Sources/, Tests/, AppTests/, AppUITests/, apple/, magra.config.json). The checker cannot be scoped from
# outside the kit, so three groups are reported but out of scope: the archived HTML mockups
# (docs/design/mockups/), the hub (hub/, including its macOS menu-bar app, which follows the macOS menu
# convention of an ellipsis on items that open a window), and the checker's `starter-files` layout rule, which
# expects the starter at the repository root because the root holds the app's own project.yml (adopt keeps the
# starter, unshipped, under apple/). MAGRA_KIT overrides the kit path.
set -euo pipefail
cd "$(dirname "$0")/.."
kit="${MAGRA_KIT:-$HOME/dev/source/magrathean/design/magra}"
[ -x "$kit/scripts/check" ] || { echo "FAIL: no magra kit at $kit (set MAGRA_KIT)" >&2; exit 1; }
out="$(mktemp)"
trap 'rm -f "$out"' EXIT
"$kit/scripts/check" . >"$out" 2>&1 || true
summary="$(grep -E '^check:' "$out" || true)"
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
