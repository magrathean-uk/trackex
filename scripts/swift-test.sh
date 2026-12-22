#!/usr/bin/env bash
# Usage: scripts/swift-test.sh [TestTarget...] [--filter <pattern>]
# Runs the Swift package tests on the macOS host; no argument runs every test target.
set -euo pipefail
. "$(dirname "$0")/_common.sh"

targets=()
filter=""
while [ $# -gt 0 ]; do
  case "$1" in
    --filter)
      [ $# -ge 2 ] && [ -n "$2" ] || fail "--filter needs a nonempty pattern"
      [ -z "$filter" ] || fail "use --filter only once"
      filter="$2"
      shift 2 ;;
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
# SwiftPM's build system copies each resource bundle (Trackex_TrackexUI.bundle) into the test bundles that link
# it, and Bundle.module in the tests reads that copy. The copy's up-to-date check hashes the source bundle's tree
# and can do so before the same build has copied its resources in, so a resource added while other modules
# recompile stays missing from the copy until the next build (the legal-file failures on the 527a291 gate).
# Removing the copies forces every build to redo them, which runs after the resource bundle is complete.
products="$BUILD_DIR/spm/out/Products"
if [ -d "$products" ]; then
  find "$products" -path '*.xctest/Contents/Resources/*.bundle' -prune -exec rm -rf {} +
fi
# SwiftPM can exit zero when a filter matched nothing. Keep output live and
# preserve Swift's failure status through pipefail.
if [ -n "$filter" ] || [ ${#targets[@]} -gt 0 ]; then
  log="$(mktemp "$BUILD_DIR/selection.XXXXXX")"
  trap 'rm "$log"' EXIT
  swift "${args[@]}" 2>&1 | tee "$log"
  # Swift Testing includes skipped cases in the run total. Require a completed case.
  grep -v "Test run with " "$log" | grep -E 'Test .* passed after |Executed [1-9][0-9]* tests?,' >/dev/null || fail "no tests executed"
else
  swift "${args[@]}"
fi
