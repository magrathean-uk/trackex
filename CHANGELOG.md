# Changelog

All notable changes to Trackex are listed here, in the [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) format. The app and the hub share one version number.

## [1.0.0] - Unreleased

The date is set by the release tag.

### Added

iPhone and Apple Watch apps
- All-time map of everywhere you have been, coloured by speed in five bands with an on-map key, a period filter and map tiles built by the hub so a large history stays fast.
- Days tab: months, records, route thumbnails, and for each day a full-screen route with distance, figures and a speed chart. Distances and speeds use kilometres or miles by region.
- Background recording on the iPhone, with a pause region that wakes recording after you have stopped, and an alert when tracking stops unexpectedly.
- Apple Watch app and complication: the watch takes over recording when the phone is left behind and hands its points to the phone.
- Zones: places that are never recorded. Points inside a zone are dropped on the device before upload, the watch sleeps in them, and the zones are restored after a reinstall from an iCloud Keychain copy.
- Import GPX files and Health workout routes, with a preview, progress, cancel and an undo that also removes the points from the hub. Export a day as GPX 1.1.
- Delete a day or an area; the deletion is queued on the phone and applied on the hub in order.
- Outbox that keeps points on the phone until the hub confirms them, uploads in the background, and says when the hub has been unreachable for ten minutes.
- First-run walkthrough ending on the Map tab. "Try with sample data" on the Welcome page shows a fictional history on a fresh phone with no hub; Settings leads from there to hub setup.
- Settings with tracking, hub, data and about sections, and licence screens listing every open-source component.
- Dark appearance only.

Hub (`trackex-hub`)
- One Rust binary with a SQLite database: accepts uploads in Overland's GeoJSON format with Trackex extensions, builds simplified day routes and map tiles, and serves history, days, tracks and tiles to the paired phone. The API is in `docs/api/hub-v1.md` with JSON Schemas and fixtures.
- HTTPS with a self-signed certificate that the phone pins when it pairs, single-use pairing codes shown as a QR code, per-device bearer tokens stored as hashes, token rotation and revocation, and a back-off on repeated wrong pairing codes.
- Private-network only: loopback, LAN, Tailscale and IPv6 unique-local and link-local addresses; connections from anywhere else are closed before the TLS handshake.
- `trackex-hub setup` installs the hub as a service for your user and prints a pairing QR code. Commands for `invite`, `status`, `devices`, `revoke`, `backup` and `migrate`.
- Consistent online backups, and a snapshot of the database before an upgrade changes its schema.
- Packages: PyPI wheels for `pipx install trackex-hub`, a Mac menu-bar app (DMG), Debian packages for amd64 and arm64, and a Docker kit. Each release carries `SHA256SUMS`, `NOTICE`, the third-party notices and a software bill of materials.
- Guides for installing, pairing, reaching the hub away from home with Tailscale or WireGuard, upgrading, backing up and uninstalling, in `docs/hub/`.

Project
- AGPL-3.0-only licence, with provenance checks for code taken from other projects and generated third-party licence files.
- Privacy notice, security policy, support, contributing and code of conduct documents.
- A local gate (`scripts/gate.sh`) in place of hosted CI: Swift tests, app builds, lint, design lint, dependency and advisory audit, secret scan, contract, provenance and licence checks, App Store readiness and hub packaging checks.

### Security

- The apps have no analytics, advertising, crash reporting or third-party SDKs; the hub has no telemetry. The threat model is in [SECURITY.md](SECURITY.md).

### Not included

- Google Timeline import (dropped), uploads made directly by the watch, and any Trackex-run cloud, relay or account.

[1.0.0]: https://github.com/magrathean-uk/trackex/commits/main
