# Source layout

Where each part of Trackex lives in the repository. Swift code for the apps is split into a Swift package (`Sources/`, tested on the Mac without a simulator) and thin app targets (`App/`). The hub is a separate Rust crate in `hub/`.

## Top level

| Path | What it is |
| --- | --- |
| `App/iOS/` | The iPhone app target: screens (Map, Days, Day, Import, Zones, Settings and onboarding in `Shell/`), the Watch link, app icon and `Info.plist` |
| `App/Watch/` | The Apple Watch app: arming, the tracker, the system services it uses (`System/`: location, motion, notifications, WatchConnectivity) and its screens |
| `App/WatchWidget/` | The Watch complication |
| `Sources/` | The Swift package with the app logic (below) |
| `Tests/` | Swift package tests, one target per module, plus shared fixtures |
| `AppTests/`, `AppUITests/` | App-level tests and UI tests that run in the simulator |
| `hub/` | The hub: Rust source, migrations, tests, fuzz targets, packaging and release scripts |
| `docs/` | This documentation, the API contract (`docs/api/`) and App Store, legal and design material |
| `fixtures/` | Shared test data (upload batches, hub request and reply fixtures, a hand-computed day, Watch payloads). Synthetic only |
| `scripts/` | Build, test, lint, audit and the local gate (`gate.sh`) |
| `tools/` | Contract checker, provenance checker, end-to-end tests, App Store screenshot tools, release helpers |
| `magra/app/MagraUI/` | The vendored design-system package the app screens are built on |
| `apple/` | The design kit's starter app; Trackex takes only `apple/Sources/MagraConfig.swift` from it, generated from `magra.config.json` |
| `Config/` | `Version.xcconfig` (version and build number) |
| `project.yml` | XcodeGen project definition; `Trackex.xcodeproj` is generated from it and not committed |
| `Package.swift`, `Package.resolved` | The Swift package and its exact dependency pins |
| `LICENSE`, `LICENSES/`, `NOTICE` | The AGPL-3.0-only licence, the licence texts of third-party code in the repository, and the source offer |
| `CHANGELOG.md`, `SECURITY.md`, `PRIVACY.md`, `SUPPORT.md`, `CONTRIBUTING.md`, `CODE_OF_CONDUCT.md`, `GLOSSARY.md` | Project documents |

## The Swift package (`Sources/`)

| Module | Responsibility |
| --- | --- |
| `TrackexCore` | Point model, upload and tile codecs, zone geometry and filtering, route segment and day figure rules, and the protocols ("seams") the other modules implement |
| `TrackexTracking` | The iPhone tracking engine on Core Location: tiers, pause region, zone exit monitoring, and the watchdog that alerts when tracking stops unexpectedly |
| `TrackexStore` | The phone's SQLite database: points, outbox rows, deletion records, import runs, zones and the Keychain zone backup |
| `TrackexHubClient` | HTTPS client with certificate pinning, pairing, token rotation, the outbox and the background uploader |
| `TrackexHistory` | Reading history back: day and track caches, route tile store, deletion scrubbing, and the sample data history |
| `TrackexImport` | GPX and Health workout route import with preview and undo |
| `TrackexWatchSync` | iPhone and Watch payloads, the Watch takeover policy, the rules for which Watch fixes become points, the Watch batch queue, the phone's heartbeat settings and the iPhone receiver |
| `TrackexUI` | Shared SwiftUI views: charts, Days, Map, licence screens and the design-system layer in `DesignSystem/` |
| `TrackexDiagnostics` | The on-device diagnostic log, and the stripping that removes coordinates and zones from a shared export |
| `TrackexE2E` | A command-line driver for end-to-end tests against a scratch hub |

Colours and fonts are defined only in `Sources/TrackexUI/DesignSystem/`; `scripts/lint-design.sh` fails on any elsewhere.

## The hub (`hub/`)

| Path | What it is |
| --- | --- |
| `hub/src/main.rs`, `cli.rs`, `cli/` | The `trackex-hub` command line: `setup`, `init`, `serve`, `invite`, `status`, `devices`, `revoke`, `migrate`, `backup`, `recovery`, `remove-data` |
| `hub/src/config.rs` | Configuration file parsing and the private-address rules |
| `hub/src/server.rs`, `tls.rs` | HTTPS server, the self-signed certificate and the private-peer filter |
| `hub/src/auth/` | Pairing, bearer tokens, rotation and revocation |
| `hub/src/api/` | HTTP handlers: ingest, history, tiles, deletion, import undo |
| `hub/src/geo/` | Day routes, simplification, visits, gaps and map tiles |
| `hub/src/store/` | SQLite access, schema migrations runner, points, invitations, tiles |
| `hub/src/backup.rs`, `backup/`, `recovery.rs`, `recovery/` | Online backups, pre-upgrade snapshots and managed recovery |
| `hub/migrations/` | Numbered SQL schema migrations |
| `hub/tests/` | Integration tests (API, pairing and TLS, CLI, backup, recovery, property tests) |
| `hub/fuzz/` | Fuzz targets for the request decoders |
| `hub/macos/` | The Mac menu-bar app that wraps the hub |
| `hub/packaging/` | Debian, Docker, systemd and PyPI packaging files |
| `hub/scripts/` | Build scripts for each package, `release-hub.sh`, `smoke.sh`, `check-backup.sh` and their tests |
| `hub/Dockerfile`, `hub/compose.yaml` | The Docker kit |
| `hub/deny.toml` | Allowed dependency licences for `cargo deny` |

## Documentation (`docs/`)

| Path | What it is |
| --- | --- |
| `docs/guides/` | Using the app and the Watch |
| `docs/hub/` | Installing and running the hub |
| `docs/architecture/` | How it works (this page and its neighbours) |
| `docs/reference/` | [HTTP API](../reference/http-api.md) and [building from source](../reference/build-from-source.md) |
| `docs/releases/` | [Versioning](../releases/versioning.md), [verification](../releases/verification.md) and release notes |
| `docs/api/` | The API contract with JSON Schemas |

Start from the [documentation index](../README.md).
