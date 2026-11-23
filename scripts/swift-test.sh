#!/usr/bin/env bash
# Usage: scripts/swift-test.sh [TestTarget...] [--filter <pattern>]
# Runs the Swift package tests on the macOS host; no argument runs every test target.
set -euo pipefail
. "$(dirname "$0")/_common.sh"

targets=()
filter=""
while [ $# -gt 0 ]; do
  case "$1" in
    --filter) [ $# -ge 2 ] || fail "--filter needs a pattern"; filter="$2"; shift 2 ;;
    -*) fail "unknown option $1" ;;
    *) targets+=("$1"); shift ;;
  esac
done

args=(test --jobs 3 --scratch-path "$BUILD_DIR/spm")
if [ ${#targets[@]} -eq 0 ]; then
  [ -z "$filter" ] || args+=(--filter "$filter")
  # The v1.1 benchmark is opt-in (scripts/bench-v11-phone.sh), never part of the default run.
  args+=(--skip TrackexBenchTests)
else
  for t in "${targets[@]}"; do
    case "$t" in *Tests) ;; *) fail "'$t' is not a test target (names end in Tests)" ;; esac
    args+=(--filter "${t}${filter:+.*$filter}")
  done
fi
swift "${args[@]}"
