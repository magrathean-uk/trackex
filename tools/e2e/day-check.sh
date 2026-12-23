#!/usr/bin/env bash
# Checks one day on the live hub against G's zones; reads only, writes nothing. Default route: the hub's SQLite
# database read-only (tools/e2e/day_check_db.py through tools/pilot/hubdb.py: ssh to the hub's machine and
# sqlite3 -readonly, or TRACKEX_HUB_DB=<copy>); no credential needed. TRACKEX_DAYCHECK_ROUTE=api uses the hub API
# instead (below).
#   tools/e2e/day-check.sh <YYYY-MM-DD> --zones <file>
# Exit 3 (database route): a level is not cached, so it cannot be judged without writing; rerun with
# TRACKEX_DAYCHECK_ROUTE=api, which makes the hub build it.
# Fails when the day has no points, a point lies inside a zone, or a line at any level (0 to 3) of
# GET /v1/tracks (database route: a cached day_geometry line) enters a zone. The zones file is a JSON array of
# {"lat","lon","radius_m"} with at least one zone; keep it outside the repository. API route only: the hub URL,
# certificate pin and tool bearer come from op-cached (TRACKEX_DAYCHECK_ITEM, required: the op:// reference of a
# 1Password item with the fields hub_url, tls_pin and bearer); they reach the checker in its environment and are never
# printed.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
usage() { echo "usage: tools/e2e/day-check.sh <YYYY-MM-DD> --zones <file>" >&2; exit 2; }
[ "$#" -eq 3 ] && [ "$2" = "--zones" ] || usage
day="$1"
zones="$3"
[[ "$day" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || usage
[ -r "$zones" ] || { echo "day-check: cannot read the zones file" >&2; exit 2; }

route="${TRACKEX_DAYCHECK_ROUTE:-db}"
case "$route" in
  db) exec python3 -I "$ROOT/tools/e2e/day_check_db.py" "$day" --zones "$zones" ;;
  api) ;;
  *) echo "day-check: TRACKEX_DAYCHECK_ROUTE must be db or api" >&2; usage ;;
esac
item="${TRACKEX_DAYCHECK_ITEM:-}"
[ -n "$item" ] || { echo "day-check: set TRACKEX_DAYCHECK_ITEM to the op:// reference of the hub's 1Password item" >&2; exit 2; }

e2e_bin="${TRACKEX_E2E_BIN:-}"
if [ -z "$e2e_bin" ]; then
  if [ -z "${CLEAN_DEV_BUILDS:-}" ]; then
    echo "error: CLEAN_DEV_BUILDS is not set; build output must go under \$CLEAN_DEV_BUILDS/trackex" >&2
    exit 2
  fi
  spm="$CLEAN_DEV_BUILDS/trackex/spm"
  swift build --package-path "$ROOT" --scratch-path "$spm" --product TrackexE2E >/dev/null 2>&1 \
    || { echo "day-check: building TrackexE2E failed" >&2; exit 1; }
  e2e_bin="$(swift build --package-path "$ROOT" --scratch-path "$spm" --show-bin-path)/TrackexE2E"
fi

url="$(op-cached "$item/hub_url")" || { echo "day-check: op-cached could not read $item/hub_url" >&2; exit 1; }
pin="$(op-cached "$item/tls_pin")" || { echo "day-check: op-cached could not read $item/tls_pin" >&2; exit 1; }
bearer="$(op-cached "$item/bearer")" || { echo "day-check: op-cached could not read $item/bearer" >&2; exit 1; }

TRACKEX_HUB_URL="$url" TRACKEX_HUB_PIN="$pin" TRACKEX_HUB_BEARER="$bearer" \
  exec "$e2e_bin" day-check "$day" --zones "$zones"
