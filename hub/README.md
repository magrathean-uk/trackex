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
| `rust-toolchain.toml` | the one Rust version the hub is checked with and released from |
| `Dockerfile`, `compose.yaml`, `.dockerignore` | the Docker image and its compose file |
| `scripts/` | build, release and smoke scripts; `scripts/tests/` tests them |

## Build and test

All scripts write build output only under `$CLEAN_DEV_BUILDS/trackex`.

```sh
cd hub
cargo build --locked
cargo test --locked
cargo clippy --locked --all-targets -- -D warnings
cargo fmt
```

In `hub/`, rustup uses the version in `rust-toolchain.toml`. With `--manifest-path hub/Cargo.toml` from the repository root it does not read that file, so set `RUSTUP_TOOLCHAIN` to the same version there. The build scripts, the Docker image and the publishing workflow take the version from that file; `rust-version` in `Cargo.toml` is only the lowest one that compiles.

| Script | Builds |
| --- | --- |
| `scripts/build-macos.sh` | `Trackex Hub.app` (universal, hardened, ad hoc signed by default) and its DMG |
| `scripts/release-macos.sh` | the Developer ID signed, notarised and stapled app and DMG, with its `.sha256` written only after every check passed (`build-macos.sh` writes one for an ad hoc build only) |
| `scripts/build-linux.sh amd64\|arm64` | a static musl binary in a container, at `$CLEAN_DEV_BUILDS/trackex/hub-linux/<arch>/trackex-hub` |
| `scripts/build-deb.sh amd64\|arm64` | `trackex-hub_<version>_<arch>.deb` |
| `scripts/build-wheels.sh [macos] [linux-x86_64] [linux-aarch64]` | the PyPI wheels (macOS universal2; Linux static musl, tagged manylinux2014 and musllinux_1_1, cross-compiled with zig) and the sdist, at `$CLEAN_DEV_BUILDS/trackex/hub-wheels/<version>/` |
| `scripts/release-hub.sh` | the whole release (below) |

The Mac app's menu and pairing logic has its own tests: `swift test --package-path hub/macos/HubLogic --scratch-path "$CLEAN_DEV_BUILDS/trackex/hub-logic"`.

Package tests: `scripts/tests/wheels.sh` (static; `wheels.sh <wheel dir>` checks built wheels and pipx-installs each one this computer can run into a fresh home), `scripts/tests/release.sh` (also runs `release-macos.sh` and `pypi-version.py` from that folder, all with stubs; `wheels.sh` runs `platforms.sh`), `deb.sh`, `docker.sh` (static by default, `--live` builds and runs; exits 77 when its compose checks could not run because `docker compose` is missing) and `macos-package.sh` (builds; `TRACKEX_MACOS_LIVE=0` skips the LaunchAgent run and every launchd change). `scripts/gate.sh` runs the hub tests, Clippy, the Mac logic tests, the static modes and `macos-package.sh` without the LaunchAgent run.

## Release

```sh
hub/scripts/release-hub.sh
```

One command builds the notarised Mac DMG, both Debian packages, the PyPI wheels and sdist, the Docker kit (build context, compose file and guides) and an image for this machine's architecture, then adds `LICENSE`, `NOTICE`, `THIRD-PARTY-NOTICES.md`, `third-party-sbom.json`, `RELEASE.txt` (version and commit) and `SHA256SUMS`, all in `$CLEAN_DEV_BUILDS/trackex/hub-release/<version>/`. It ends by printing the command that signs `SHA256SUMS`; run it before anything is uploaded ([what the signature proves](../docs/releases/verification.md)). The Mac app and the `.deb` carry `NOTICE` and the third-party notices too.

The workflow below publishes to PyPI only. The Mac app, the Debian packages, the Docker kit and the tag need this script and a release on GitHub, or their users never get the version: follow every step in [Versioning](../docs/releases/versioning.md#steps-of-a-release). The wheels and sdist this script builds are not the bytes the workflow uploaded and are never published, so for a published version put the files from PyPI in their place and write the checksums again before you sign:

```sh
sums="$(shasum -a 256 $(ls | grep -v '^SHA256SUMS'))" && printf '%s\n' "$sums" > SHA256SUMS
```

It needs macOS, a running docker daemon (colima) and a committed tree (`--allow-dirty` for a test build). The DMG needs a Developer ID Application certificate in the keychain and the notary profile `trackex-notary`. If the notary service cannot be reached or refuses the profile, the script stops before the builds with that message. Without the certificate or the profile it builds and checksums everything else, prints the one missing step and exits 3:

1. Create a Developer ID Application certificate (Xcode > Settings > Accounts > Manage Certificates > + > Developer ID Application).
2. `xcrun notarytool store-credentials trackex-notary --apple-id <Apple ID> --team-id <TEAMID>`

### PyPI

`hub/pyproject.toml` makes the hub a PyPI package (maturin, `bindings = "bin"`, the way ruff and uv ship): each wheel carries only the `trackex-hub` binary, `LICENSE`, `NOTICE` and the third-party notices, so `pipx install trackex-hub` needs no Rust. The version comes from `Cargo.toml`. maturin comes from PyPI through `uvx` at the version pinned in `pyproject.toml` and `build-wheels.sh`; zig comes with its `zig` extra, fixed by the cut-off date `tools_before` in `build-wheels.sh` (nothing uploaded to PyPI later is considered); never run maturin in `hub/` itself, the script stages the package first.

A push to `main` that increases the stable `hub/Cargo.toml` version triggers [Publish Trackex Hub](../.github/workflows/publish-hub.yml). Update the corresponding crate entry in `Cargo.lock` together with the manifest. The app has its own version ([Versioning](../docs/releases/versioning.md)). Regenerate third-party notices when dependencies change.

One job runs the hub's tests on Linux; the macOS job builds and checks the three wheels and source distribution. Both must pass before the separate Linux job publishes that artifact from the main-only `pypi` environment. PyPI knows that job as the trusted publisher of `trackex-hub`, so no token is stored, and each file is uploaded with an attestation that names this workflow and the exact bytes it uploaded. The local release scripts still only prepare files.

Once PyPI lists the new version, finish the [steps of a release](../docs/releases/versioning.md#steps-of-a-release): mark it as published in [Versioning](../docs/releases/versioning.md), its release notes and [CHANGELOG.md](../CHANGELOG.md), and add its row and hashes to [Channel evidence](../docs/releases/channel-evidence.md).

An unchanged version is skipped, as is a published one that holds exactly the universal2 Mac wheel, the Linux x86_64 and aarch64 wheels and the source distribution. A downgrade or incomplete release stops the workflow. If publication fails before any upload, rerun the failed job. For a partial upload, compare PyPI hashes against the build summary and recover only missing files from the original artifact with `uv publish`. Never replace an existing file or use a fresh build to complete a partial release.
