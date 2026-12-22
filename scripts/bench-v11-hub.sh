#!/usr/bin/env bash
# Usage: scripts/bench-v11-hub.sh [sizes]   (default 100000,500000,1000000; 5M is optional: 5000000)
# v1.1 map-at-scale benchmark, hub side: loads synthetic histories through the hub's ingest path and
# times the all-time tracks reads. TRACKEX_BENCH_VARIETY=wide makes every day drive somewhere new. Heavy: run nothing else beside it. Writes hub-results.jsonl and the
# reply dumps (synthetic coordinates, never commit them) under $CLEAN_DEV_BUILDS/trackex/bench/v11.
set -euo pipefail
. "$(dirname "$0")/_common.sh"

export TRACKEX_BENCH_SIZES="${1:-100000,500000,1000000}"
export CARGO_TARGET_DIR="$BUILD_DIR/cargo"
exec cargo run --release -j 3 --manifest-path hub/Cargo.toml --features bench --example v11_bench
