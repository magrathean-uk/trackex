# Build from source

This page shows how to build the hub and the apps from the source, run the tests, and run the local gate that every change must pass. GitHub runs only the code scanning; the gate runs on your own computer.

If you only want to run a hub, you do not need to build anything: install it from PyPI or a package ([the hub guides](../hub/README.md)).

## What you need

| To build | You need |
| --- | --- |
| The hub only | Linux, macOS or Windows with WSL2; Rust through `rustup`, which installs the version in `hub/rust-toolchain.toml` when you run `cargo` in `hub/`; a C compiler and CMake (for the TLS library) |
| The iPhone and Watch apps | A Mac with Xcode 27.3, XcodeGen and SwiftLint |
| The Mac hub app | A Mac with Xcode 27.3, and Rust 1.101.0 with both targets: `rustup toolchain install 1.101.0 --profile minimal --target aarch64-apple-darwin --target x86_64-apple-darwin` |
| The whole gate | The first two of the above, plus `cargo-audit`, `cargo-deny`, `gitleaks`, `jq` and Python 3. `shellcheck` and the Docker CLI are used when present |

The build, test and lint scripts in `scripts/` write their output under `$CLEAN_DEV_BUILDS/trackex` and refuse to run without that variable. Set it once per shell to any folder you like:

```sh
export CLEAN_DEV_BUILDS="$HOME/trackex-builds"
```

Get the source:

```sh
git clone https://github.com/magrathean-uk/trackex.git
cd trackex
```

## Build and test the hub

1. Build the release binary:

   ```sh
   cargo build --release --manifest-path hub/Cargo.toml
   ```

   The binary is `hub/target/release/trackex-hub`.

2. Check it runs:

   ```sh
   hub/target/release/trackex-hub --version
   ```

   ```text
   trackex-hub 1.2.0
   ```

3. Run the hub's tests:

   ```sh
   cargo test --manifest-path hub/Cargo.toml
   ```

   The run ends with `test result: ok.` for each test binary.

To try the binary you built, follow the [pipx guide](../hub/install-pipx.md) from the `setup` step, using `hub/target/release/trackex-hub` in place of `trackex-hub`.

## Build and test the apps

Run these on a Mac from the repository root.

1. Build the iPhone app with its Watch app for the simulator, unsigned:

   ```sh
   scripts/build-apps.sh
   ```

   This runs `xcodegen generate` (the Xcode project is generated from `project.yml` and not committed), then `xcodebuild`. It also compiles the app's unit and UI tests, but does not run them. It prints nothing more on success and exits 0.

   This is a Debug build. Before an archive, also run `scripts/build-apps.sh --release`: it builds the Release configuration for a real iPhone, still unsigned, and finds code that only a Debug build accepts.

2. Run the Swift package tests:

   ```sh
   scripts/swift-test.sh
   ```

   To run one test target, or a subset of it:

   ```sh
   scripts/swift-test.sh TrackexCoreTests --filter Zone
   ```

The build scripts never sign.

### Run the app on your own iPhone

The bundle identifiers and the App Group in the source belong to the publisher's team, so replace them with your own.

1. Create `Config/Signing.local.xcconfig`, which git ignores and `Config/Signing.xcconfig` includes, with your team ID:

   ```text
   DEVELOPMENT_TEAM = <your team ID>
   ```

2. Replace `com.magrathean.trackex` with an identifier of your own in every `PRODUCT_BUNDLE_IDENTIFIER` in `project.yml`, and in `WKCompanionAppBundleIdentifier` and `CFBundleURLName` in `App/Watch/Info.plist`. Keep the endings: the Watch app is `<yours>.watchkitapp` and its widget `<yours>.watchkitapp.widget`.
3. Replace the App Group `group.com.magrathean.trackex.watch` with one of your own in `App/Watch/TrackexWatch.entitlements`, `App/WatchWidget/TrackexWatchWidget.entitlements`, `App/Watch/UI/WatchStatusModel.swift` and `App/WatchWidget/ComplicationState.swift`. All four must be the same.
4. Run `xcodegen generate`, open `Trackex.xcodeproj` in Xcode, choose your iPhone and run the **Trackex** scheme.

Steps 2 and 3 change tracked files: leave them out of a pull request.

## Lint

```sh
scripts/lint.sh
scripts/lint-design.sh
```

`scripts/lint.sh` runs SwiftLint in strict mode, `cargo fmt --check` on the hub, and fails on any em dash in a markdown file. `scripts/lint-design.sh` fails on a colour or font defined outside `Sources/TrackexUI/DesignSystem/`. To fix hub formatting, run `cargo fmt --manifest-path hub/Cargo.toml`.

## The local gate

```sh
scripts/gate.sh
```

The gate runs every check below, carries on past a failure, and exits non-zero if any failed. It prints `== <step>` before each step. The last line is `GATE PASSED`, or `GATE FAILED:` with the names of the steps that failed, and in brackets what was not run.

| Step | What it checks |
| --- | --- |
| `hub-build` | The hub builds; the steps up to `hub-check-backup` use it |
| `swift-test` | Swift package tests, with the phone's end-to-end cases against that hub |
| `e2e-upload`, `e2e-deletions`, `e2e-tests` | The phone's store, outbox and client upload to and delete from a scratch hub, and these checks fail on seeded faults |
| `hub-smoke`, `hub-check-backup` | The hub's smoke and backup check scripts against a scratch hub |
| `build-apps` | iPhone and Watch apps build, and `AppTests` and `AppUITests` compile |
| `lint` | SwiftLint, `cargo fmt`, no em dashes in markdown |
| `lint-design` | Colours and fonts only in the design system |
| `audit-deps` | `cargo audit` for the hub and its fuzz builds, yanked crates included, hub licence policy (`cargo deny check licenses` with `hub/deny.toml`), exact Swift dependency pins, and an advisory lookup for the Swift pins |
| `gitleaks` | No secrets in the working tree |
| `history-secrets` | No secrets anywhere in the git history |
| `provenance` | Code taken from other projects names its source |
| `contract` | Every API fixture matches its schema |
| `magra` | The copied design kit is unedited (`magra.lock`) |
| `appstore` | App Store readiness: `Info.plist` keys, purpose strings, privacy manifests, version, entitlements |
| `appstore-listing` | The App Store text is the one for this version; listed as not run until the owner has copied it |
| `legal`, `legal-test` | Third-party licence files are up to date, and the tests of the scripts in `scripts/` |
| `tool-tests` | The tests of the release, contract, provenance and pilot tools, of the design lint and of the guard that puts `Package.resolved` back after a build |
| `e2e-ui-test-static`, `e2e-watch-shots-static`, `e2e-day-check-db` | The end-to-end scripts against stand-ins, and the day check against a fixture database (no simulator, no hub). The first also runs the tests of `tools/e2e/reset_check.py`, which checks what a reset leaves on the phone, and of `tools/e2e/newest_runtime.py`, which picks the simulator runtime |
| `hub-test`, `hub-clippy` | The hub's tests, and Clippy without warnings |
| `hub-logic` | The Mac hub app's menu and pairing logic |
| `hub-release`, `hub-wheels`, `hub-deb`, `hub-docker` | Hub packaging scripts, in their static modes (no containers); `hub-deb` also checks the systemd unit that ships |
| `hub-macos-package` | Builds the Mac hub app and DMG, without starting the service |

The gate does not run `AppTests` or `AppUITests`, which need a simulator (`tools/e2e/ui-test.sh`; set `TRACKEX_UI_APP_TESTS=1` to include `AppTests`), the Release build, or the live modes of the packaging tests. A step that could not check anything on your computer, such as `hub-docker` without Docker, is listed as not run too. The header of `scripts/gate.sh` has the full list. Say in your pull request if your change needs one of them.

The advisory lookup needs the network. Without it, set `TRACKEX_AUDIT_OFFLINE=1`; the step then skips the lookup with a warning.

The gate is heavy, and so are the app builds, the packaging and release scripts, the benchmarks and the screenshot capture. Run one of them at a time on a computer. While working on a change, run the targeted test first and the gate once at the end. A change is done when the gate exits zero. [CONTRIBUTING.md](../../CONTRIBUTING.md) has the rest of the rules for changes.

## If it does not work

- `error: CLEAN_DEV_BUILDS is not set`: set it as above.
- `xcodegen: command not found` or `swiftlint: command not found`: install the tool and run the script again.
- A hub test fails only on your machine: run it alone with `cargo test --manifest-path hub/Cargo.toml <test name>` and read its message; tests use only the synthetic data in `fixtures/`.

For problems using Trackex rather than building it, see [Troubleshooting](../guides/troubleshooting.md).
