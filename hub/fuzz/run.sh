#!/usr/bin/env bash
# Seeds and runs every fuzz target for FUZZ_SECONDS (default 600) each, then removes the build.
# Linux build box only (libFuzzer needs nightly). Crash inputs stay in artifacts/<target>/.
# Usage: hub/fuzz/run.sh [target...]
set -uo pipefail
cd "$(dirname "$0")"
unset CARGO_TARGET_DIR   # keep the instrumented build in fuzz/target, removed at the end
seconds=${FUZZ_SECONDS:-600}
jobs=${HOSTMAN_JOBS:-$(nproc)}
stable=${RUSTUP_TOOLCHAIN_STABLE:-1.98.1}
targets=("$@")
[ ${#targets[@]} -gt 0 ] || targets=(ingest_overland ingest_routes timestamp recovery_journal delete_bodies)

rustup toolchain list | grep -q '^nightly' || rustup toolchain install nightly --profile minimal
command -v cargo-fuzz >/dev/null || RUSTUP_TOOLCHAIN=$stable cargo install --locked cargo-fuzz
RUSTUP_TOOLCHAIN=$stable cargo run -q --example make_seeds || exit 1

rc=0
for t in "${targets[@]}"; do
  mkdir -p "corpus/$t" "artifacts/$t"
  extra=()
  # The route target keeps one hub (SQLite, Tokio) alive across inputs on purpose.
  [ "$t" = ingest_routes ] && extra+=(-detect_leaks=0)
  echo "== $t (${seconds}s, $jobs jobs)"
  cargo +nightly fuzz run "$t" "corpus/$t" -- -max_total_time="$seconds" -jobs="$jobs" -workers="$jobs" \
    -print_final_stats=1 -timeout=10 -rss_limit_mb=4096 ${extra[@]+"${extra[@]}"} >"fuzz-$t.out" 2>&1 || rc=1
  runs=$(cat fuzz-*.log 2>/dev/null | sed -n 's/^stat::number_of_executed_units: *//p' | awk '{s+=$1} END {print s+0}')
  crashes=$(find "artifacts/$t" -type f | wc -l)
  corpus=$(find "corpus/$t" -type f | wc -l)
  echo "$t executions=$runs corpus=$corpus artifacts=$crashes" | tee -a fuzz-summary.txt
  mkdir -p "logs/$t" && mv fuzz-*.log "logs/$t/" 2>/dev/null
done
cargo +nightly clean -q 2>/dev/null; rm -rf target corpus
exit $rc
