# trackex-hub

The Trackex hub: one Rust binary with a SQLite database that receives the phone's and watch's points, builds routes and map tiles, and serves them back over HTTPS with a pinned self-signed certificate. The API is in [docs/api/hub-v1.md](../docs/api/hub-v1.md). Installing and running it: [docs/hub/](../docs/hub/README.md).

## Layout

| Path | What |
| --- | --- |
| `src/` | the hub (`main.rs`, `cli.rs` for the commands, `config.rs`, `server.rs`, `api/`, `auth/`, `tls.rs`, `backup.rs`, `geo/`) |
| `migrations/` | SQLite schema migrations, applied by `serve` and `migrate` |
| `tests/` | integration tests |
| `macos/TrackexHubApp/` | the Mac menu-bar app that runs the hub as a LaunchAgent |
| `packaging/macos/` | the app's Info.plist template |
| `packaging/linux/` | the Debian package (unit, `/usr/bin` wrapper, maintainer scripts) and the Docker entrypoint |
| `packaging/trackex-hub.service` | the unit of the private WireGuard deployment |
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
| `scripts/release-hub.sh` | the whole release (below) |

Package tests: `scripts/tests/release.sh`, `deb.sh`, `docker.sh` (static by default, `--live` builds and runs) and `macos-package.sh` (builds; `TRACKEX_MACOS_LIVE=0` skips the LaunchAgent run). `scripts/gate.sh` runs the static modes and `macos-package.sh` without the LaunchAgent run.

## Release

```sh
~/.agents/skills/plan/scripts/hostload.sh hub/scripts/release-hub.sh
```

One command builds the notarised Mac DMG, both Debian packages, the Docker kit (build context, compose file and guides) and an image for this machine's architecture, then adds `LICENSE`, `NOTICE`, `THIRD-PARTY-NOTICES.md`, `third-party-sbom.json`, `RELEASE.txt` (version and commit) and `SHA256SUMS`, all in `$CLEAN_DEV_BUILDS/trackex/hub-release/<version>/`. The Mac app and the `.deb` carry `NOTICE` and the third-party notices too.

It needs macOS, a running docker daemon (colima) and a committed tree (`--allow-dirty` for a test build). The DMG needs a Developer ID Application certificate in the keychain and the notary profile `trackex-notary`. Without them the script builds and checksums everything else, prints the one missing step and exits 3:

1. Create a Developer ID Application certificate (Xcode > Settings > Accounts > Manage Certificates > + > Developer ID Application).
2. `xcrun notarytool store-credentials trackex-notary --apple-id <Apple ID> --team-id <TEAMID>`

Bump `version` in `Cargo.toml` before a release; the app, the packages and the file names take it from there. Regenerate the third-party notices first when `Cargo.lock` changed (`scripts/generate-third-party-legal.py --write`).
