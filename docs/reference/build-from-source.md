# Build from source

This page shows how to build the hub and the apps from the source, run the tests, and run the local gate that every change must pass. Trackex has no hosted CI: the gate runs on your own computer.

If you only want to run a hub, you do not need to build anything: install it from PyPI or a package ([the hub guides](../hub/README.md)).

## What you need

| To build | You need |
| --- | --- |
| The hub only | Linux, macOS or Windows with WSL2; current stable Rust (`rustup`), a C compiler and CMake (for the TLS library) |
| The iPhone and Watch apps | A Mac with Xcode 27.2, XcodeGen and SwiftLint |
| The whole gate | Both of the above, plus `cargo-audit`, `cargo-deny`, `gitleaks` and Python 3. `shellcheck` and the Docker CLI are used when present |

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
   trackex-hub 1.0.2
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

   This runs `xcodegen generate` (the Xcode project is generated from `project.yml` and not committed), then `xcodebuild`. It prints nothing more on success and exits 0.

2. Run the Swift package tests:

   ```sh
   scripts/swift-test.sh
   ```

   To run one test target, or a subset of it:

   ```sh
   scripts/swift-test.sh TrackexCoreTests --filter Zone
   ```

To run the app on your own iPhone you need your own Apple developer team and signing settings; the build scripts never sign.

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

The gate runs every check below, carries on past a failure, and exits non-zero if any failed. It prints `== <step>` before each step and, at the end, `GATE FAILED:` with the names of the steps that failed.

| Step | What it checks |
| --- | --- |
| `swift-test` | Swift package tests |
| `build-apps` | iPhone and Watch apps build |
| `lint` | SwiftLint, `cargo fmt`, no em dashes in markdown |
| `lint-design` | Colours and fonts only in the design system |
| `audit-deps` | `cargo audit`, hub licence policy (`cargo deny check licenses` with `hub/deny.toml`), exact Swift dependency pins, and an advisory lookup for the Swift pins |
| `gitleaks` | No secrets in the working tree |
| `history-secrets` | No secrets anywhere in the git history |
| `provenance` | Code taken from other projects names its source |
| `contract` | Every API fixture matches its schema |
| `appstore` | App Store readiness: `Info.plist` keys, purpose strings, privacy manifests, version, entitlements |
| `legal`, `legal-test` | Third-party licence files are up to date |
| `hub-release`, `hub-wheels`, `hub-deb`, `hub-docker` | Hub packaging scripts, in their static modes (no containers) |
| `hub-macos-package` | Builds the Mac hub app and DMG, without starting the service |

The advisory lookup needs the network. Without it, set `TRACKEX_AUDIT_OFFLINE=1`; the step then skips the lookup with a warning.

The gate is heavy. While working on a change, run the targeted test first and the gate once at the end. A change is done when the gate exits zero. [CONTRIBUTING.md](../../CONTRIBUTING.md) has the rest of the rules for changes.

## If it does not work

- `error: CLEAN_DEV_BUILDS is not set`: set it as above.
- `xcodegen: command not found` or `swiftlint: command not found`: install the tool and run the script again.
- A hub test fails only on your machine: run it alone with `cargo test --manifest-path hub/Cargo.toml <test name>` and read its message; tests use only the synthetic data in `fixtures/`.

For problems using Trackex rather than building it, see [Troubleshooting](../guides/troubleshooting.md).
