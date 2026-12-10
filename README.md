<div align="center">

<img src="docs/assets/trackex-icon.png" width="128" height="128" alt="Trackex app icon">

# Trackex

**Self-hosted location history for iPhone and Apple Watch.**

[![Licence: AGPL-3.0](https://img.shields.io/badge/licence-AGPL--3.0-blue)](LICENSE)
[![Platform: iOS 26.4 and watchOS 26.4](https://img.shields.io/badge/platform-iOS%2026.4%20%7C%20watchOS%2026.4-lightgrey)](#build-from-source)
[![Hub on PyPI](https://img.shields.io/pypi/v/trackex-hub?label=hub)](https://pypi.org/project/trackex-hub/)

[Product page](https://magrathean.uk/solutions/trackex/) · [Documentation](https://magrathean.uk/solutions/trackex/docs/) · [Releases](https://github.com/magrathean-uk/trackex/releases) · [Hub on PyPI](https://pypi.org/project/trackex-hub/) · [Support](SUPPORT.md)

<br>

<img src="docs/assets/screenshot-map.png" width="200" alt="The Map tab: two weeks of sample trips around San Jose, coloured by speed">&nbsp;
<img src="docs/assets/screenshot-days.png" width="200" alt="The Days tab: monthly and yearly totals, records and a list of days">&nbsp;
<img src="docs/assets/screenshot-day.png" width="200" alt="One day's route on the map with its distance, time and top speed">&nbsp;
<img src="docs/assets/screenshot-watch.png" width="200" alt="The Apple Watch app showing Tracking with a Stop button">

<sub>Screenshots use the app's sample data: fictional trips in San Jose.</sub>

</div>

## What it is

Trackex keeps a map of everywhere you have been. The iPhone app and the Apple Watch app record your location and speed in the background, and a small hub on a computer you run at home keeps the history. Nothing goes to a cloud.


- **Map**: every recorded day on one map, coloured by speed.
- **Days**: totals for the month and the year, your records, and a list of days. Open a day for its route, distance, time and a speed chart.
- **Apple Watch**: leave the iPhone behind and the Watch keeps recording, then hands its points to the iPhone.
- **Zones**: mark places such as home and work. Points inside a zone are removed on the device before anything is uploaded.
- **Import and export**: GPX files and Health workout routes in, with a preview and an undo. Any day out as GPX.
- **Deletion**: delete a day or an area on the phone and the hub deletes it too.
- **Sample data**: tap **Try with Sample Data** on the first screen to look around before you set up a hub. Nothing is recorded or uploaded while it is on.

Not included: a Watch that uploads by itself, and any cloud or relay run by us.

## How it works

```mermaid
flowchart LR
    W["Apple Watch<br>records when the iPhone is away"] -- "points" --> P["iPhone app<br>records, keeps an outbox, draws the map"]
    P -- "HTTPS, pinned certificate" --> H["Trackex hub<br>on your own computer"]
    H -- "map and days" --> P
    H --- D[("SQLite<br>database")]
```

- **iPhone**: records in the background, even when locked. Points wait in an outbox on the phone until the hub confirms it has them.
- **Apple Watch**: while armed, the Watch keeps a background location session so it can take over by itself when the iPhone is not with you. watchOS shows the Trackex icon at the top of the watch face while that session runs; **Stop** on the Watch ends it. After the Watch restarts, open Trackex on it once to arm it again.
- **Hub**: one program and one SQLite database on a Mac, Linux machine or Windows PC with WSL2 on your home network. It accepts connections from your local network by default, uses a self-signed certificate that the phone pins when it pairs, and pairs phones with a one-time QR code.

Away from home, the phone reaches the hub through a VPN into your home network. See [Reach the hub away from home](docs/hub/away-from-home.md).

## Install

### iPhone and Apple Watch app

Trackex for iPhone, with its Apple Watch app, is coming to the App Store. Until it is there, you can [build it from source](#build-from-source) and install it on your own devices with your own Apple developer account.

### Hub

The hub runs on a Mac, a Linux machine or a Windows PC with WSL2 that stays on at home.

| Install | From | Guide |
| --- | --- | --- |
| pipx, on any of them | [PyPI](https://pypi.org/project/trackex-hub/) | [Install with pipx](https://magrathean.uk/solutions/trackex/docs/hub/install-pipx/) |
| Mac menu-bar app | [GitHub releases](https://github.com/magrathean-uk/trackex/releases/latest) | [Install on a Mac](https://magrathean.uk/solutions/trackex/docs/hub/install-mac/) |
| Debian or Ubuntu package | [GitHub releases](https://github.com/magrathean-uk/trackex/releases/latest) | [Install on Debian or Ubuntu](https://magrathean.uk/solutions/trackex/docs/hub/install-debian/) |
| Docker | [GitHub releases](https://github.com/magrathean-uk/trackex/releases/latest) | [Run in Docker](https://magrathean.uk/solutions/trackex/docs/hub/install-docker/) |

The same guides are in [docs/hub/](docs/hub/README.md).

## Quick start

1. **Install the hub** on a computer that stays on at home. With pipx installed ([full guide](docs/hub/install-pipx.md)):

   ```sh
   pipx install trackex-hub
   trackex-hub setup
   ```

   `setup` installs the hub as a service for your user, starts it and ends with a pairing QR code. On Linux the end of the output looks like this (the address is your computer's own):

   ```text
   installed and started the hub service (/home/you/.config/systemd/user/trackex-hub.service)
   trackex-hub: waiting for the hub at https://192.0.2.10:8443
   the hub is ready at https://192.0.2.10:8443
   (a QR code)
   Next: scan the code with Trackex on the phone. Another code: trackex-hub invite --qr. State: trackex-hub status. Remove: trackex-hub setup --uninstall (keeps the data).
   ```

2. **Install the app and allow location.** Install Trackex on your iPhone and open it. Tap **Get Started**, then **Allow Location**. Allow While Using, then **Always** when iOS asks, with Precise Location on, so Trackex can record with the phone locked. Tap **Continue** on the next page.

3. **Pair with your hub.** On **Set up hub**, tap **My Invitation Is Ready**, then **Scan QR Code** and point the camera at the code on the computer. Check that the host and certificate fingerprint match your hub and tap **Pair with This Hub**. The app tests the connection, offers an optional Health import and opens the map. Then go about your day: the Map and Days tabs fill as you move. Details: [Pair your phone](docs/hub/pairing.md).

If it does not work, see [Troubleshooting](docs/guides/troubleshooting.md). The full walk-through is [Getting started](docs/guides/getting-started.md).

## Documentation

| Topic | Guides |
| --- | --- |
| Start | [Getting started](docs/guides/getting-started.md) · [Try with sample data](docs/guides/sample-data.md) · [FAQ](docs/guides/faq.md) · [Troubleshooting](docs/guides/troubleshooting.md) |
| Use the app | [iPhone app](docs/guides/iphone-app.md) · [Apple Watch](docs/guides/apple-watch.md) · [Zones and privacy](docs/guides/zones-and-privacy.md) · [Import and export](docs/guides/import-and-export.md) |
| Install the hub | [Overview and choosing an install](docs/hub/README.md) · [pipx](docs/hub/install-pipx.md) · [Mac app](docs/hub/install-mac.md) · [Debian or Ubuntu](docs/hub/install-debian.md) · [Docker](docs/hub/install-docker.md) |
| Run the hub | [Pair your phone](docs/hub/pairing.md) · [Away from home](docs/hub/away-from-home.md) · [Upgrade, back up and uninstall](docs/hub/maintenance.md) · [Configuration](docs/hub/configuration.md) · [Command line](docs/hub/cli.md) |
| Understand it | [Architecture](docs/architecture/overview.md) · [Security model](docs/architecture/security-model.md) · [Data and retention](docs/architecture/data-and-retention.md) · [Watch handover](docs/architecture/watch-handover.md) · [Source layout](docs/architecture/source-layout.md) · [HTTP API](docs/reference/http-api.md) |
| Releases | [Versioning](docs/releases/versioning.md) · [Verify a release](docs/releases/verification.md) · [Release notes](docs/releases/release-notes-1.0.2.md) · [Changelog](CHANGELOG.md) |
| Build | [Build from source](docs/reference/build-from-source.md) · [Contributing](CONTRIBUTING.md) · [Hub source and packaging](hub/README.md) |

Everything, including policies and release records: [docs/README.md](docs/README.md).

## Verify a release

Hub releases on GitHub list the SHA-256 of every file in `SHA256SUMS`, signed as `SHA256SUMS.asc` with the release key in [RELEASE_SIGNING_KEY.asc](RELEASE_SIGNING_KEY.asc). Its fingerprint is:

```text
A8D0 E923 E503 293D 7497  1EFC D363 2193 7AEB BDAA
```

```sh
gpg --import RELEASE_SIGNING_KEY.asc
gpg --verify SHA256SUMS.asc SHA256SUMS
shasum -a 256 -c SHA256SUMS --ignore-missing   # sha256sum on Linux
```

Every step, including the Mac app's notarisation and PyPI installs: [Verifying a release](docs/releases/verification.md).

## Privacy

- No account, no analytics, no advertising, no third-party SDKs.
- Your location and Health workout routes go only to the hub you run and pair with. We never see them.
- Places you mark as zones are removed on your iPhone and Watch before anything is uploaded.
- Sample data records nothing and uploads nothing.

The full statement is in [PRIVACY.md](PRIVACY.md). What the design protects against, and what it does not, is in [SECURITY.md](SECURITY.md).

## Build from source

| Component | Where | What it is |
| --- | --- | --- |
| iPhone app | `App/iOS` | recording, outbox, map, days, import, settings |
| Watch app and complication | `App/Watch`, `App/WatchWidget` | recording while the phone is away |
| Swift packages | `Sources/` | core types and hub contract, phone store (GRDB), tracking, hub client and outbox, history, import, UI design system |
| Hub | `hub/` | one Rust binary and a SQLite database, with Mac, Debian, Docker and PyPI packaging |
| Contract | `docs/api/`, `fixtures/` | hub API, device payloads, JSON Schemas, checked by `tools/contract/check.py` |

Requirements: iOS 26.4 and watchOS 26.4 or later on the devices; macOS with Xcode 27.2, Swift 6.4 tools, XcodeGen and SwiftLint for the apps; Rust 1.89 or later for the hub; `cargo-audit`, `cargo-deny` and `gitleaks` for the full gate.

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

There is no hosted CI. `scripts/gate.sh` is the gate: Swift tests, app builds, lint, design lint, dependency audit, secret scan, provenance, contract and third-party licence checks, App Store readiness and the hub packaging checks. To run a hub you built yourself, run `trackex-hub setup` from the binary `cargo build` produces. More in [Build from source](docs/reference/build-from-source.md) and [CONTRIBUTING.md](CONTRIBUTING.md).

## Licence

Trackex is free software under the [GNU Affero General Public License, version 3 only](LICENSE). See [NOTICE](NOTICE), [REUSE.toml](REUSE.toml) for the licence of each file, [provenance](docs/provenance.md) for code taken from other projects, the open-source components (generated by `scripts/generate-third-party-legal.py` into `Sources/TrackexUI/Resources/` for the app and [docs/legal/](docs/legal/) for the hub) and [citation metadata](CITATION.cff).

- Use it for any purpose, including commercially.
- If you distribute a changed Trackex, or run a changed hub for others over a network, publish your source under the same licence and use your own name.
- Only the maintainer changes the official Trackex, through reviewed pull requests. See [CONTRIBUTING.md](CONTRIBUTING.md).

Trackex was created by György Bolyki and is published by MAGRATHEAN UK LTD.

## Help

Questions, bug reports and feature requests: [SUPPORT.md](SUPPORT.md). Security problems: [SECURITY.md](SECURITY.md), never a public issue. Product page: [magrathean.uk/solutions/trackex](https://magrathean.uk/solutions/trackex/).

<sub>© 2026 MAGRATHEAN UK LTD · [Legal](https://github.com/magrathean-uk/.github/blob/main/LEGAL.md)</sub>
