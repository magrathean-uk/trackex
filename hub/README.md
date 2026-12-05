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

Package tests: `scripts/tests/wheels.sh` (static; `wheels.sh <wheel dir>` checks built wheels and pipx-installs each one this computer can run into a fresh home), `scripts/tests/release.sh`, `deb.sh`, `docker.sh` (static by default, `--live` builds and runs) and `macos-package.sh` (builds; `TRACKEX_MACOS_LIVE=0` skips the LaunchAgent run). `scripts/gate.sh` runs the static modes and `macos-package.sh` without the LaunchAgent run.

## Release

```sh
~/.agents/skills/plan/scripts/hostload.sh hub/scripts/release-hub.sh
```

One command builds the notarised Mac DMG, both Debian packages, the PyPI wheels and sdist, the Docker kit (build context, compose file and guides) and an image for this machine's architecture, then adds `LICENSE`, `NOTICE`, `THIRD-PARTY-NOTICES.md`, `third-party-sbom.json`, `RELEASE.txt` (version and commit) and `SHA256SUMS`, all in `$CLEAN_DEV_BUILDS/trackex/hub-release/<version>/`. The Mac app and the `.deb` carry `NOTICE` and the third-party notices too.

It needs macOS, a running docker daemon (colima) and a committed tree (`--allow-dirty` for a test build). The DMG needs a Developer ID Application certificate in the keychain and the notary profile `trackex-notary`. Without them the script builds and checksums everything else, prints the one missing step and exits 3:

1. Create a Developer ID Application certificate (Xcode > Settings > Accounts > Manage Certificates > + > Developer ID Application).
2. `xcrun notarytool store-credentials trackex-notary --apple-id <Apple ID> --team-id <TEAMID>`

### PyPI

`hub/pyproject.toml` makes the hub a PyPI package (maturin, `bindings = "bin"`, the way ruff and uv ship): each wheel carries only the `trackex-hub` binary, `LICENSE`, `NOTICE` and the third-party notices, so `pipx install trackex-hub` needs no Rust. The version comes from `Cargo.toml`. maturin and zig come from PyPI through `uvx` at the versions pinned in `pyproject.toml` and `build-wheels.sh`; never run maturin in `hub/` itself, the script stages the package first.

Nothing uploads automatically. After a release, upload its PyPI files by hand with a PyPI API token scoped to the `trackex-hub` project (create the project with the first upload):

```sh
UV_PUBLISH_TOKEN=<pypi token> uv publish $CLEAN_DEV_BUILDS/trackex/hub-release/<version>/trackex_hub-<version>*
```

The glob takes the three wheels and the sdist and nothing else in the release. A version cannot be uploaded twice; bump `Cargo.toml` for a fix. To rehearse, upload to TestPyPI first with `--publish-url https://test.pypi.org/legacy/` and a TestPyPI token, then `pipx install --index-url https://test.pypi.org/simple/ trackex-hub`.

Bump `version` in `Cargo.toml` before a release; the app, the packages and the file names take it from there. Regenerate the third-party notices first when `Cargo.lock` changed (`scripts/generate-third-party-legal.py --write`).
