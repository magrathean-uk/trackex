<div align="center">

<img src="assets/trackex-icon.png" width="96" height="96" alt="Trackex app icon">

# Trackex documentation

Guides for the iPhone app, the Apple Watch app and the self-hosted hub.

[Repository README](../README.md) · [Product page](https://magrathean.uk/solutions/trackex/) · [Hub on PyPI](https://pypi.org/project/trackex-hub/)

</div>

New to Trackex? Read [Getting started](guides/getting-started.md) first. It takes you from nothing to a recorded day.

## Start here

| Guide | What it covers |
| --- | --- |
| [Getting started](guides/getting-started.md) | Install a hub, pair the phone, allow the permissions, record your first day |
| [Try with sample data](guides/sample-data.md) | Look around with fictional trips before you set anything up, what is off, how to leave it |
| [FAQ](guides/faq.md) | Short answers to common questions |
| [Troubleshooting](guides/troubleshooting.md) | Symptoms and fixes for the phone, the Watch and the hub |

## Use the app

| Guide | What it covers |
| --- | --- |
| [iPhone app](guides/iphone-app.md) | Map, Days, a day's details, Settings, speed colours |
| [Apple Watch](guides/apple-watch.md) | What the Watch does, arming, taking over from the phone, re-arming after a restart, the icon on the watch face |
| [Zones and privacy](guides/zones-and-privacy.md) | Places to leave out, what leaves the phone, permissions |
| [Import and export](guides/import-and-export.md) | GPX and Health import, GPX export, deleting a day or everything |

## Run the hub

| Guide | What it covers |
| --- | --- |
| [Hub overview](hub/README.md) | What the hub is and which install to choose |
| [Install with pipx](hub/install-pipx.md) | `pipx install trackex-hub`, then `trackex-hub setup`, on macOS, Linux or WSL2 |
| [Install on a Mac](hub/install-mac.md) | The Trackex Hub menu-bar app |
| [Install on Debian or Ubuntu](hub/install-debian.md) | The `.deb` package as a system service |
| [Run in Docker](hub/install-docker.md) | The Docker kit and compose file |
| [Pair your phone](hub/pairing.md) | One-time QR codes, revoking a device |
| [Reach the hub away from home](hub/away-from-home.md) | A VPN into your home network |
| [Upgrade, back up and uninstall](hub/maintenance.md) | Upgrades, backups, restore, removing the hub |
| [Configuration](hub/configuration.md) | Every configuration key and its default |
| [Command line](hub/cli.md) | Every `trackex-hub` command and flag |
| [Hub source and packaging](../hub/README.md) | Building and releasing the hub |

## Understand it

| Document | What it covers |
| --- | --- |
| [Architecture](architecture/overview.md) | Components and how data moves between them |
| [Security model](architecture/security-model.md) | Trust boundaries, pairing, certificate pinning, tokens, what someone on your network can and cannot do |
| [Data and retention](architecture/data-and-retention.md) | What is stored where, for how long, and how it is deleted |
| [Watch handover](architecture/watch-handover.md) | How the phone and the Watch decide which one records, without counting anything twice |
| [Source layout](architecture/source-layout.md) | Where things are in the repository |
| [HTTP API](reference/http-api.md) | Overview of the hub API |
| [Hub API v1 and device payloads](api/hub-v1.md) | The full contract, with JSON Schemas in [api/schemas/](api/schemas/) |
| [Hub restore recovery contract](api/restore-recovery.md) | How the hub and the phone recover history after a restore (experimental in 1.0) |
| [Swift seams](api/swift-seams.md) | Interfaces between the Swift packages |
| [Design](design/DESIGN.md) | The design system, with mockups in [design/mockups/](design/mockups/) |
| [Glossary](../GLOSSARY.md) | The words used in the code and these docs |

## Releases

| Document | What it covers |
| --- | --- |
| [Versioning](releases/versioning.md) | Version scheme, which app and hub versions work together |
| [Verify a release](releases/verification.md) | Checking a downloaded release before you install it |
| [Release notes 1.0.2](releases/release-notes-1.0.2.md) | What 1.0.2 contains |
| [Changelog](../CHANGELOG.md) | Changes between releases |
| [Acceptance protocol](acceptance/protocol.md) | How a release is accepted |
| [Release 1 acceptance](acceptance/release-1.md) | Acceptance record for release 1, with the earlier [build 10 record](acceptance/release-1-build-10.md) and its [notes](acceptance/release-notes.md) |
| [Pilot protocol](pilot/protocol.md) | How the pilot builds were tested on the devices |
| [Map benchmark](perf/v11-bench.md) | Map performance at scale |
| [Checks on request](perf/on-request.md) | Measurements and pictures no other run starts, with the command for each |
| [App Store submission](appstore/README.md) | Metadata, review notes, privacy answers and screenshots |

## Project and legal

| Document | What it covers |
| --- | --- |
| [Privacy](../PRIVACY.md) | What the app reads and where it goes |
| [Security policy](../SECURITY.md) | How to report a security problem, and the threat model |
| [Support](../SUPPORT.md) | Getting help and what to include in a report; the published support page source is [legal/support.md](legal/support.md) |
| [Contributing](../CONTRIBUTING.md) | How to build, test and send a change |
| [Build from source](reference/build-from-source.md) | Build, test and the local gate |
| [Code of conduct](../CODE_OF_CONDUCT.md) | How we work together |
| [Agent context](../AGENTS.md) | Commands and rules for coding agents working in this repository |
| [Licence](../LICENSE) | GNU Affero General Public License, version 3 only; other licence texts in [LICENSES/](../LICENSES/) |
| [Notice](../NOTICE) | Copyright and how the source is offered |
| [REUSE.toml](../REUSE.toml) | The licence and copyright of every file, checked with `reuse lint` |
| [Release signing key](../RELEASE_SIGNING_KEY.asc) | The OpenPGP public key that signs each release's `SHA256SUMS` ([how to verify](releases/verification.md)) |
| [Citation](../CITATION.cff) | How to cite Trackex |
| [Provenance](provenance.md) | Code taken from other projects |
| [Hub third-party notices](legal/hub-third-party-notices.md) | Every library compiled into the hub, with its licence; machine-readable in [legal/hub-third-party-sbom.json](legal/hub-third-party-sbom.json) |
| [App Store URLs](legal/app-store-urls.md) | The marketing, privacy and support pages for the App Store record |
