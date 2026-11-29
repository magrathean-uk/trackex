# Trackex

Personal location and speed history. The iPhone app and its Apple Watch app record where you have been and how fast you were moving, and send it only to your own Trackex hub, a small self-hosted Rust server. The main view is an all-time map of everywhere you have been, coloured by speed.

Status: 1.0. Licensed under AGPL-3.0-only ([LICENSE](LICENSE)); copyright (C) 2026 Magrathean UK Ltd.

## What works today

- **Recording**: the iPhone records in the background. The Watch app takes over when the phone is left behind and hands its points to the phone, which uploads them.
- **Zones**: places you mark as zones never leave the phone. Points inside a zone are dropped on the device before anything is uploaded.
- **Map, Days and Settings**: an all-time map coloured by speed with a period filter, a list of days with each day's route, figures and speed chart, and an alert when tracking stops unexpectedly.
- **Import and export**: GPX files and Health workout routes in (with a preview and an undo), one day out as GPX.
- **Deletion**: delete a day or an area on the phone; the hub deletes the points too.
- **Hub**: HTTPS with a self-signed certificate the phone pins when it pairs, one-time pairing codes shown as a QR code, revocable devices, consistent backups and upgrades that snapshot the database first.

Not in 1.0: Google Timeline import, a watch that uploads on its own, any Trackex-run cloud or relay.

## Components

| Component | Where | What it is |
| --- | --- | --- |
| iPhone app | `App/iOS` | recording, outbox, map, days, import, settings |
| Watch app and complication | `App/Watch`, `App/WatchWidget` | recording while the phone is away |
| Swift packages | `Sources/` | core types and hub contract, phone store (GRDB), tracking, hub client and outbox, history, import, UI design system |
| Hub | `hub/` | one Rust binary and a SQLite database, with Mac, Debian, Docker and PyPI packaging |
| Contract | `docs/api/`, `fixtures/` | hub API, device payloads, JSON Schemas, checked by `tools/contract/check.py` |

## Requirements

- iOS 26.4 and watchOS 26.4 or later on the devices.
- To build the apps: macOS with Xcode 27.2, Swift 6.4 tools, XcodeGen and SwiftLint.
- To build the hub: Rust 1.89 or later. Running it needs a Mac, Linux machine or WSL2 on your own network.
- For the full gate: `cargo-audit`, `cargo-deny` and `gitleaks`.

## First run

1. Install the app. Its Welcome page has **Try with sample data**: a fictional history on a fresh phone, with no hub, no recording and no upload. Settings has a way out into hub setup.
2. To use it for real, install a hub (below) and pair the phone with its one-time QR code ([pairing](docs/hub/pairing.md)).
3. Allow location, While Using first and then Always, with Precise Location on; the app explains why before iOS asks. Health access is asked only when you import workout routes.

## The hub

The hub runs on a computer you own, on your home network, and serves only private addresses. Away from home the phone reaches it through Tailscale or WireGuard; never put a proxy in front of it ([away from home](docs/hub/away-from-home.md)).

```sh
pipx install trackex-hub
trackex-hub setup
```

That is the install for a published hub release on macOS, Linux or WSL2; `setup` ends with a pairing QR code. The same release also ships a Mac menu-bar app (DMG), Debian packages (amd64, arm64) and a Docker kit. To run a build from this repository instead, use `cargo build --manifest-path hub/Cargo.toml` and run `trackex-hub setup` from the binary it produces.

- Install, pairing, away from home, upgrade, backup, uninstall: [docs/hub/](docs/hub/README.md).
- Building and releasing the hub: [hub/README.md](hub/README.md). The API: [docs/api/hub-v1.md](docs/api/hub-v1.md).

## Build and test

Every script needs `$CLEAN_DEV_BUILDS` set and writes build output only under `$CLEAN_DEV_BUILDS/trackex`.

```sh
scripts/build-apps.sh                       # XcodeGen, then the iPhone app with its Watch app (simulator, unsigned)
scripts/swift-test.sh                       # all Swift package tests
scripts/swift-test.sh TrackexUITests --filter DateText
cargo build --manifest-path hub/Cargo.toml
cargo test --manifest-path hub/Cargo.toml
scripts/lint.sh                             # swiftlint, cargo fmt, markdown checks
scripts/gate.sh                             # the whole local gate
```

There is no hosted CI. `scripts/gate.sh` is the gate: Swift tests, app builds, lint, design lint, dependency audit, secret scan, provenance, contract and third-party licence checks, App Store readiness and the hub packaging checks. Details are in [CONTRIBUTING.md](CONTRIBUTING.md).

## Privacy and security

Trackex has no analytics, no advertising and no third-party SDKs. Location and Health routes go only to the hub you pair with. The full statement is in [PRIVACY.md](PRIVACY.md); what the design does and does not protect against is in [SECURITY.md](SECURITY.md).

## Licence and notices

- Trackex: AGPL-3.0-only ([LICENSE](LICENSE)); how the source is offered is in [NOTICE](NOTICE).
- Code taken from other projects: [NOTICE](NOTICE) and [docs/provenance.md](docs/provenance.md).
- Open-source components: generated by `scripts/generate-third-party-legal.py` into `Sources/TrackexUI/Resources/` (app) and [docs/legal/](docs/legal/) (hub).

## Problems and questions

Bug reports, feature requests and questions: [SUPPORT.md](SUPPORT.md). Security problems: [SECURITY.md](SECURITY.md), never a public issue. Changes: [CHANGELOG.md](CHANGELOG.md). All documentation: [docs/README.md](docs/README.md).
