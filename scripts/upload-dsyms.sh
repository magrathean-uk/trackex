#!/bin/bash
# Uploads an archive's dSYMs, with sources, to GlitchTip so crash frames symbolicate.
# Usage: upload-dsyms.sh <glitchtip-project> <path/to/App.xcarchive>
# It works on any archive that still exists, so a skipped or failed upload can be made up later:
#   scripts/upload-dsyms.sh trackex <path/to/Trackex.xcarchive>
# The crash server's API answers only through the full VPN profile; it refuses the DNS-only one.
# Token: SENTRY_AUTH_TOKEN, else `op-cached "$SENTRY_TOKEN_REF"` (a 1Password reference; one of the two is required).
# Set SKIP_DSYM_UPLOAD=1 to skip on purpose; any other failure stops the release script.
set -euo pipefail
[ $# -eq 2 ] || { echo "usage: $0 <project> <archive>" >&2; exit 2; }
project=$1 archive=$2
if [ "${SKIP_DSYM_UPLOAD:-0}" = 1 ]; then
  echo "dSYM upload skipped (SKIP_DSYM_UPLOAD=1)" >&2
  exit 0
fi
[ -d "$archive/dSYMs" ] || { echo "no dSYMs in $archive" >&2; exit 1; }
if [ -z "${SENTRY_AUTH_TOKEN:-}" ]; then
  [ -n "${SENTRY_TOKEN_REF:-}" ] || { echo "set SENTRY_AUTH_TOKEN, or SENTRY_TOKEN_REF to the token's 1Password reference" >&2; exit 2; }
  command -v op-cached >/dev/null || { echo "op-cached not on PATH" >&2; exit 1; }
  SENTRY_AUTH_TOKEN=$(op-cached "$SENTRY_TOKEN_REF")
  export SENTRY_AUTH_TOKEN
fi
export SENTRY_URL=${SENTRY_URL:-https://crash.magrathean.uk}
export SENTRY_ORG=${SENTRY_ORG:-magrathean} SENTRY_PROJECT=$project
rc=0
if command -v sentry-cli >/dev/null; then
  sentry-cli debug-files upload --org "$SENTRY_ORG" --project "$project" --include-sources --wait "$archive/dSYMs" || rc=$?
else
  sentry debug-files upload --include-sources --wait "$archive/dSYMs" || rc=$?
fi
if [ "$rc" -ne 0 ]; then
  echo "dSYM upload failed (exit $rc). If the server refused it, connect the full VPN profile (DNS-only is not enough) and run:" >&2
  echo "  $0 $project '$archive'" >&2
fi
exit "$rc"
