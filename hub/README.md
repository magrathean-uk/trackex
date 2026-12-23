# trackex-hub

The Trackex hub: one Rust binary with a SQLite database that receives the phone's and watch's points, builds routes and map tiles, and serves them back over HTTPS with a pinned self-signed certificate. The API is in [docs/api/hub-v1.md](../docs/api/hub-v1.md). Installing and running it: [docs/hub/](../docs/hub/README.md).

The hub serves TLS 1.3, preferring X25519MLKEM768 with X25519 fallback; existing certificate pins stay unchanged.

## Layout

| Path | What |
| --- | --- |
| `src/` | the hub (`main.rs`, `cli.rs` for the commands, `setup.rs` for `setup`, `config.rs`, `server.rs`, `api/`, `auth/`, `tls.rs`, `backup.rs`, `geo/`) |
| `migrations/` | SQLite schema migrations, applied by `serve` and `migrate` |
| `tests/` | integration tests |
| `macos/TrackexHubApp/` | the Mac menu-bar app that runs the hub as a LaunchAgent |
| `macos/HubLogic/` | a Swift package that tests that app's menu and pairing logic |
| `packaging/macos/` | the app's Info.plist template |
| `pyproject.toml`, `packaging/pypi/` | the PyPI package (maturin) and its readme |
| `packaging/linux/` | the Debian package (unit, `/usr/bin` wrapper, maintainer scripts) and the Docker entrypoint |
| `packaging/trackex-hub.service` | a systemd unit for a native install under its own `trackex` user, with the sandboxing options and the config in `/etc/trackex-hub/config.toml` (the Debian package ships its own unit) |
| `Dockerfile`, `compose.yaml`, `.dockerignore` | the Docker image and its compose file |
| `scripts/` | build, release and smoke scripts; `scripts/tests/` tests them |

## Build and test

All scripts write build output only under `$CLEAN_DEV_BUILDS/trackex`.

```sh
cargo build --manifest-path hub/Cargo.toml
cargo test --manifest-path hub/Cargo.toml
cargo fmt --manifest-path hub/Cargo.toml
```

| Script | Builds |
| --- | --- |
| `scripts/build-macos.sh` | `Trackex Hub.app` (universal, hardened, ad hoc signed by default) and its DMG |
| `scripts/release-macos.sh` | the Developer ID signed, notarised and stapled app and DMG |
| `scripts/build-linux.sh amd64\|arm64` | a static musl binary in a container, at `$CLEAN_DEV_BUILDS/trackex/hub-linux/<arch>/trackex-hub` |
| `scripts/build-deb.sh amd64\|arm64` | `trackex-hub_<version>_<arch>.deb` |
| `scripts/build-wheels.sh [macos] [linux-x86_64] [linux-aarch64]` | the PyPI wheels (macOS universal2; Linux static musl, tagged manylinux2014 and musllinux_1_1, cross-compiled with zig) and the sdist, at `$CLEAN_DEV_BUILDS/trackex/hub-wheels/<version>/` |
| `scripts/release-hub.sh` | the whole release (below) |

The Mac app's menu and pairing logic has its own tests: `swift test --package-path hub/macos/HubLogic --scratch-path "$CLEAN_DEV_BUILDS/trackex/hub-logic"`. `hub/scripts/tests/service.sh` checks the systemd unit's hardening and paths without a build.

Package tests: `scripts/tests/wheels.sh` (static; `wheels.sh <wheel dir>` checks built wheels and pipx-installs each one this computer can run into a fresh home), `scripts/tests/release.sh`, `deb.sh`, `docker.sh` (static by default, `--live` builds and runs) and `macos-package.sh` (builds; `TRACKEX_MACOS_LIVE=0` skips the LaunchAgent run). `scripts/gate.sh` runs the hub tests, Clippy, the Mac logic tests, `service.sh`, the static modes and `macos-package.sh` without the LaunchAgent run.

## Release

```sh
hub/scripts/release-hub.sh
```

One command builds the notarised Mac DMG, both Debian packages, the PyPI wheels and sdist, the Docker kit (build context, compose file and guides) and an image for this machine's architecture, then adds `LICENSE`, `NOTICE`, `THIRD-PARTY-NOTICES.md`, `third-party-sbom.json`, `RELEASE.txt` (version and commit) and `SHA256SUMS`, all in `$CLEAN_DEV_BUILDS/trackex/hub-release/<version>/`. It ends by printing the command that signs `SHA256SUMS`; run it before anything is uploaded ([what the signature proves](../docs/releases/verification.md)). The Mac app and the `.deb` carry `NOTICE` and the third-party notices too.

It needs macOS, a running docker daemon (colima) and a committed tree (`--allow-dirty` for a test build). The DMG needs a Developer ID Application certificate in the keychain and the notary profile `trackex-notary`. Without them the script builds and checksums everything else, prints the one missing step and exits 3:

1. Create a Developer ID Application certificate (Xcode > Settings > Accounts > Manage Certificates > + > Developer ID Application).
2. `xcrun notarytool store-credentials trackex-notary --apple-id <Apple ID> --team-id <TEAMID>`

### PyPI

`hub/pyproject.toml` makes the hub a PyPI package (maturin, `bindings = "bin"`, the way ruff and uv ship): each wheel carries only the `trackex-hub` binary, `LICENSE`, `NOTICE` and the third-party notices, so `pipx install trackex-hub` needs no Rust. The version comes from `Cargo.toml`. maturin comes from PyPI through `uvx` at the version pinned in `pyproject.toml` and `build-wheels.sh`; zig comes with its `zig` extra and is not pinned itself; never run maturin in `hub/` itself, the script stages the package first.

A push to `main` that increases the stable `hub/Cargo.toml` version triggers [Publish Trackex Hub](../.github/workflows/publish-hub.yml). Update the corresponding crate entry in `Cargo.lock` together with the manifest. The app has its own version ([Versioning](../docs/releases/versioning.md)). Regenerate third-party notices when dependencies change.

The macOS job builds and checks the three wheels and source distribution. The separate Linux job publishes that artifact using a token restricted to `trackex-hub` in the main-only `pypi` environment. Only the publish step receives the token. If the parent token is revoked, replace the restricted environment secret before the next release. The local release scripts still only prepare files.

Once PyPI lists the new version, mark it as published in [Versioning](../docs/releases/versioning.md), its release notes and [CHANGELOG.md](../CHANGELOG.md), and add its row and hashes to [Channel evidence](../docs/releases/channel-evidence.md).

An unchanged or fully published version is skipped. A downgrade or incomplete release stops the workflow. If publication fails before any upload, rerun the failed job. For a partial upload, compare PyPI hashes against the build summary and recover only missing files from the original artifact with `uv publish`. Never replace an existing file or use a fresh build to complete a partial release.
