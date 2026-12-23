#!/usr/bin/env bash
# The local gate: runs every step below, carries on past a failure and exits non-zero if any step failed. It is
# heavy: run one build at a time on a machine (docs/reference/build-from-source.md).
# It does not run these suites, so a pass says nothing about them:
# - AppTests and AppUITests: build-apps compiles both, tools/e2e/ui-test.sh runs them on a simulator
#   (AppTests with TRACKEX_UI_APP_TESTS=1);
# - the Release build for a device: scripts/build-apps.sh --release, before an archive;
# - the live modes of the hub packaging tests;
# - the phone's upgrade case against an older hub, unless TRACKEX_TEST_OLD_HUB_BINARY names a published 1.0.2.
# The last line names what was not run, with the steps that could not check anything on this computer.
set -uo pipefail
. "$(dirname "$0")/_common.sh"

failed=()
not_run=(AppTests AppUITests "the Release build" "the live packaging tests")
step() {
  local name="$1"; shift
  echo "== $name"
  "$@" && return 0
  failed+=("$name")
  return 1
}
# A step that may find nothing to check here (no Docker, a text only the owner has) says so with status 77, as
# Automake's tests do. It is then neither a pass nor a failure. Every other step fails on 77 as on any status.
step_or_skip() {
  local name="$1" status=0; shift
  echo "== $name"
  "$@" || status=$?
  case "$status" in
    0) ;;
    77) echo "$name: not run" >&2; not_run+=("$name") ;;
    *) failed+=("$name") ;;
  esac
}
S="$ROOT/scripts"
E="$ROOT/tools/e2e"
H="$ROOT/hub/scripts/tests"
hub_target="$BUILD_DIR/hub-target"
# One Rust version for every cargo command below, the scripts' own included. rustup reads it from
# hub/rust-toolchain.toml only for a command run in hub/; the first one installs it with its components.
(cd hub && cargo --version)
hub_toolchain="$(sed -n 's/^channel = "\([0-9.]*\)"$/\1/p' hub/rust-toolchain.toml)"
[ -z "$hub_toolchain" ] || export RUSTUP_TOOLCHAIN="$hub_toolchain"
# The hub comes first: the phone's end-to-end tests skip themselves without one, and the scripts below start it. Only
# a hub this run has built is used, so a failed build cannot be covered by an older binary.
if step hub-build env CARGO_TARGET_DIR="$hub_target" \
  cargo build --locked --manifest-path hub/Cargo.toml --bin trackex-hub; then
  hub_bin="$hub_target/debug/trackex-hub"
  step swift-test env TRACKEX_TEST_HUB_BINARY="$hub_bin" "$S/swift-test.sh"
  [ -n "${TRACKEX_TEST_OLD_HUB_BINARY:-}" ] || not_run+=("the upgrade case against an older hub")
  # The real phone store, outbox and client against that hub on loopback; no simulator.
  step e2e-upload env TRACKEX_HUB_BIN="$hub_bin" "$E/e2e-upload.sh"
  step e2e-deletions env TRACKEX_HUB_BIN="$hub_bin" "$E/e2e-upload.sh" --deletions
  step e2e-tests "$E/tests/run.sh"
  step hub-smoke env CARGO_TARGET_DIR="$hub_target" "$H/smoke.sh"
  step hub-check-backup env CARGO_TARGET_DIR="$hub_target" "$H/check-backup.sh"
else
  step swift-test "$S/swift-test.sh"
  not_run+=("every test that needs the hub")
fi
step build-apps "$S/build-apps.sh"
step lint "$S/lint.sh"
step lint-design "$S/lint-design.sh"
step audit-deps "$S/audit-deps.sh"
step gitleaks gitleaks dir . --config .gitleaks.toml --no-banner --redact
step history-secrets "$S/check-history-secrets.sh"
step provenance python3 -I tools/provenance/check.py
step contract python3 -I tools/contract/check.py
step magra python3 -I scripts/check-magra-lock.py
# App Store readiness (B8, replacing the B6.5 plist step): Info.plist keys and purpose strings, privacy manifests
# against the code's required-reason APIs, version, release-safe entitlements and docs/appstore.
step appstore "$S/check-appstore-readiness.sh"
# Whether the listing text is the one for this version; only the owner can copy it from App Store Connect.
step_or_skip appstore-listing "$S/check-appstore-readiness.sh" --listing
# After swift-test, which resolves the SwiftPM checkouts the app inventory is read from.
step legal python3 -I scripts/generate-third-party-legal.py --check
step legal-test python3 -I -B -m unittest discover -s scripts/tests -p 'test_*.py'
step tool-tests "$S/tests/tool-tests.sh"
# The end-to-end scripts against stand-ins (no simulator, no hub), and the day check's database route.
step e2e-ui-test-static bash "$E/tests/ui-test-static.sh"
step e2e-watch-shots-static "$E/tests/watch-shots-static.sh"
step e2e-day-check-db python3 -I -B "$E/tests/test_day_check_db.py"
# The hub's own checks, as the hub-test and hub-clippy lanes run them on Linux.
step hub-test env CARGO_TARGET_DIR="$hub_target" cargo test --locked --manifest-path hub/Cargo.toml
step hub-clippy env CARGO_TARGET_DIR="$hub_target" \
  cargo clippy --locked --all-targets --manifest-path hub/Cargo.toml -- -D warnings
# The Mac hub's menu and pairing logic, a Swift package of its own that swift-test does not reach.
step hub-logic swift test --jobs 3 --package-path hub/macos/HubLogic --scratch-path "$BUILD_DIR/hub-logic"
# Hub packaging: the release script and the package tests in their static modes (no containers);
# macos-package.sh builds the app and DMG but skips the live LaunchAgent run.
step hub-release "$H/release.sh"
step hub-wheels "$H/wheels.sh"
step hub-deb "$H/deb.sh"
step_or_skip hub-docker "$H/docker.sh"
step hub-macos-package env TRACKEX_MACOS_LIVE=0 "$H/macos-package.sh"

missing="$(printf ', %s' "${not_run[@]}")"
if [ ${#failed[@]} -gt 0 ]; then
  echo "GATE FAILED: ${failed[*]} (not run: ${missing#, })" >&2
  exit 1
fi
echo "GATE PASSED (not run: ${missing#, })"
