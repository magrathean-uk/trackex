#!/usr/bin/env bash
# Usage: scripts/bench-v11-phone.sh [sizes]   (default 100000,500000,1000000; 500000-wide for the wide variety history)
# v1.1 map-at-scale benchmark, phone side: decodes the reply dumps of scripts/bench-v11-hub.sh and builds the
# map's draw input at every level, one size and level per process, in release mode. Heavy: run nothing
# else beside it. Appends to phone-results.jsonl next to the dumps. Opt-in: the suite skips itself without
# TRACKEX_V11_DIR, so scripts/swift-test.sh never runs it. Route tiles the hub run dumped are drawn first
# (V11TileBenchTests); TRACKEX_BENCH_LEVELS="3" limits the tracks levels (tile mode loads only level 3).
set -euo pipefail
. "$(dirname "$0")/_common.sh"

export TRACKEX_V11_DIR="${TRACKEX_V11_DIR:-$BUILD_DIR/bench/v11}"
sizes="${1:-100000,500000,1000000}"
flags=(-c release -Xswiftc -enable-testing --scratch-path "$BUILD_DIR/spm-bench")
swift build --build-tests --jobs 3 "${flags[@]}"
levels="${TRACKEX_BENCH_LEVELS:-3 2 1 0}"
for size in ${sizes//,/ }; do
  if [ -d "$TRACKEX_V11_DIR/$size/tiles" ]; then
    echo "== size $size route tiles"
    TRACKEX_V11_TILES=$size swift test --skip-build "${flags[@]}" --filter V11TileBenchTests
  fi
  for level in $levels; do
    # Two runs of each cell; the report takes the faster (the machine is shared).
    for run in 1 2; do
      echo "== size $size level $level run $run"
      TRACKEX_V11_SIZE=$size TRACKEX_V11_LEVEL=$level \
        swift test --skip-build "${flags[@]}" --filter TrackexBenchTests
    done
  done
done
