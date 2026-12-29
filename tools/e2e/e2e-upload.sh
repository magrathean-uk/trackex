#!/usr/bin/env bash
# End-to-end upload and deletion check against a scratch hub on loopback.
#   tools/e2e/e2e-upload.sh              10,000 points through hub restarts, a start refused without the certificate
#                                      and one pin mismatch
#   tools/e2e/e2e-upload.sh --deletions  day and area deletion around queued, in-flight and late batches
# Builds trackex-hub and TrackexE2E under $CLEAN_DEV_BUILDS/trackex, runs the scenario in a scratch
# directory there and exits non-zero when any check fails. The scratch directory is kept on failure.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
usage() { echo "usage: tools/e2e/e2e-upload.sh [--deletions]" >&2; exit 2; }
mode=()
# No argument, or exactly --deletions: an empty argument is not the same as none.
if [ "$#" -ne 0 ]; then
  [ "$#" -eq 1 ] && [ "$1" = "--deletions" ] || usage
  mode=(--deletions)
fi
if [ -z "${CLEAN_DEV_BUILDS:-}" ]; then
  echo "error: CLEAN_DEV_BUILDS is not set; build output must go under \$CLEAN_DEV_BUILDS/trackex" >&2
  exit 2
fi
BUILD="$CLEAN_DEV_BUILDS/trackex"
mkdir -p "$BUILD/e2e"

hub_bin="${TRACKEX_HUB_BIN:-}"
if [ -z "$hub_bin" ]; then
  CARGO_TARGET_DIR="$BUILD/hub-target" cargo build --quiet --manifest-path "$ROOT/hub/Cargo.toml" --bin trackex-hub
  hub_bin="$BUILD/hub-target/debug/trackex-hub"
fi
e2e_bin="${TRACKEX_E2E_BIN:-}"
if [ -z "$e2e_bin" ]; then
  swift build --package-path "$ROOT" --scratch-path "$BUILD/spm" --product TrackexE2E >"$BUILD/e2e/swift-build.log" 2>&1 \
    || { tail -n 40 "$BUILD/e2e/swift-build.log" >&2; exit 1; }
  e2e_bin="$(swift build --package-path "$ROOT" --scratch-path "$BUILD/spm" --show-bin-path)/TrackexE2E"
fi

work="$(mktemp -d "$BUILD/e2e/run.XXXXXX")"
if "$e2e_bin" upload --hub "$hub_bin" --work "$work" "${mode[@]+"${mode[@]}"}"; then
  rm -rf "$work"
else
  status=$?
  echo "e2e-upload: failed; scratch kept at $work" >&2
  exit "$status"
fi
