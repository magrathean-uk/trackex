<p align="center">
  <img src=".github/icon.png" width="96" height="96" alt="">
</p>

<h1 align="center">Trackex</h1>

<p align="center">Self-hosted location and speed history for iPhone and Apple Watch.</p>

<p align="center">
  <a href="https://apps.apple.com/app/id6842465010">App Store</a> ·
  <a href="https://magrathean.uk/solutions/trackex/">Website</a> ·
  <a href="https://github.com/magrathean-uk/trackex/tree/main/docs">Documentation</a> ·
  <a href="https://github.com/magrathean-uk/trackex/releases">Releases</a>
</p>

- **iPhone** and Apple Watch apps record your location and speed in the background, written in Swift.
- The **hub** is one Rust program with a SQLite database. It runs on a Mac, Linux machine or Windows PC with WSL2 on your home network.
- The phone talks to the hub over HTTPS with a pinned certificate and pairs with a one-time QR code. There is no cloud or account. The iPhone app sends only anonymous crash reports and usage counts to Magrathean, never locations or routes.
- Zones such as home and work are applied on the device, so points inside them are removed before anything is uploaded.

> [!NOTE]
> Development happens in this repository. Raising the stable hub version on `main` triggers the package checks and the public PyPI release.

## Documentation

The guides are in [docs/](docs/README.md) and on the [product site](https://magrathean.uk/solutions/trackex/docs/):

- [Getting started](docs/guides/getting-started.md), [sample data](docs/guides/sample-data.md), [FAQ](docs/guides/faq.md) and [troubleshooting](docs/guides/troubleshooting.md)
- Using the [iPhone app](docs/guides/iphone-app.md), the [Apple Watch app](docs/guides/apple-watch.md), [zones and privacy](docs/guides/zones-and-privacy.md) and [import and export](docs/guides/import-and-export.md)
- Installing the hub: [overview](docs/hub/README.md), [pipx](docs/hub/install-pipx.md), [Mac app](docs/hub/install-mac.md), [Debian or Ubuntu](docs/hub/install-debian.md) and [Docker](docs/hub/install-docker.md)
- Running the hub: [pairing](docs/hub/pairing.md), [away from home](docs/hub/away-from-home.md), [maintenance](docs/hub/maintenance.md), [configuration](docs/hub/configuration.md) and [command line](docs/hub/cli.md)
- How it works: [architecture](docs/architecture/overview.md), [security model](docs/architecture/security-model.md), [data and retention](docs/architecture/data-and-retention.md), [Watch handover](docs/architecture/watch-handover.md) and [HTTP API](docs/reference/http-api.md)
- Releases: [versioning](docs/releases/versioning.md), [verifying a release](docs/releases/verification.md) and the [changelog](CHANGELOG.md)
- Development: [local gate and build from source](docs/reference/build-from-source.md), [source layout](docs/architecture/source-layout.md) and [CONTRIBUTING.md](CONTRIBUTING.md)

### Getting started

Install the hub on a computer that stays on at home. With [pipx](docs/hub/install-pipx.md) installed:

```sh
pipx install trackex-hub
trackex-hub setup
```

`setup` installs the hub as a service for your user, starts it and ends with a pairing QR code. Then, in the app, allow location, choose **My Invitation Is Ready**, scan the code, check the certificate fingerprint and pair. Details: [pair your phone](docs/hub/pairing.md).

Away from home, the phone reaches the hub through a VPN into your home network: [away from home](docs/hub/away-from-home.md).

## Features

- **Map**: every recorded day on one map, coloured by speed.
- **Days**: totals for the month and year, your records, and a list of days with route, distance, time and a speed chart for each.
- **Apple Watch**: keeps recording when the iPhone is left behind, then hands its points to the iPhone.
- **Outbox**: points wait on the phone until the hub confirms it has them.
- **Zones**: places where recording is suppressed and existing points are removed.
- **Import and export**: GPX files and Health workout routes in, with a preview and an undo; any day out as GPX.
- **Deletion**: delete a day or an area on the phone and the hub deletes it too.
- **Sample data**: look around the app before you set up a hub. Nothing is recorded or uploaded.

## Screenshots

<p align="center">
  <img src="docs/assets/screenshot-map.png" width="200" alt="The Map tab: two weeks of sample trips around San Jose, coloured by speed">
  <img src="docs/assets/screenshot-days.png" width="200" alt="The Days tab: the total for the month, a row for the year and records, and a list of days">
  <img src="docs/assets/screenshot-watch.png" width="200" alt="The Apple Watch app showing Tracking, Phone left behind, with a Stop button">
</p>

The screenshots use sample data: fictional trips in San Jose. They were taken in a simulator from version 2027.1.0, and the Watch state is staged.

## Security

Report vulnerabilities by email as described in [SECURITY.md](SECURITY.md), never in a public issue. Data handling is in [PRIVACY.md](PRIVACY.md).

## Licence

Free software under the [GNU Affero General Public License, version 3 only](LICENSE), with an [additional permission under section 7](LICENSE-EXCEPTION) to link sentry-cocoa, including its Apple Public Source License 2.0 parts, for crash reports. See [NOTICE](NOTICE), [REUSE.toml](REUSE.toml) and [provenance](docs/provenance.md) for the licence of each file and for code taken from other projects.

## Credits

Created by György Bolyki and published by MAGRATHEAN UK LTD. Third-party components are listed in [docs/legal/](docs/legal/).
