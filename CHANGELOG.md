# Changelog

All notable changes to Trackex are listed here, in the [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) format. The versions below are hub and source releases. The iPhone and Watch apps go to the App Store as version 1.0, which contains every app change listed here.

## [Unreleased]

### Changed

- The iPhone app, the Watch app and its complication are version 1.0 for their first App Store release. The hub stays 1.0.2.

### Added

- **Reset Trackex** in iPhone Settings erases the iPhone and Apple Watch apps' data, including the iCloud Keychain copy of zones, and returns to Welcome. Hub history is kept. A failed step is shown with its error code and recorded in a short reset log.

## [1.0.2] - 2026-12-10

### Added

iPhone and Apple Watch apps
- A new look across every screen (the magra design system), with Title Case buttons and the iPhone's own Back button on a day.
- Map: **Show My Routes** appears when no route is in view and frames your whole history. Lines are thinner when zoomed out, and overlapping routes keep their speed colour instead of turning white. A large history is drawn from the hub's tiles, and the map says when routes are held back until the hub confirms a change (**Your routes come back once the hub confirms the latest change.**) or when recording is on hold for your zones.
- Day: a ring marks where each trip started and a square where it ended, left out inside zones and deleted areas.
- Settings: the sync counters sit inside **Upload details** (for example **12 waiting**, **3 not sent**). **Hub** has a copyable address and **Unpair**. **Version** replaces **Build**. **Source code** opens the public repository. The tab shows a **Recording on hold** badge while zones are being restored.
- Zones: the smallest radius for a new zone is 25 m, in 5 m steps (zones made earlier keep theirs). **Add Zone Here** opens on your last recorded point, or your region, when there is no fix.
- Pairing: **Scan QR Code** leads, with **Paste Invitation** and **Choose Photo** as fallbacks. **Pair** waits until there is an invitation.
- Watch: the iPhone's Watch page says what the Watch does, and the Watch shows no handover line until there is one.
- Sample data: the trips' speeds vary more, with slow junctions.

Hub (`trackex-hub`)
- TLS 1.3 only, preferring the hybrid post-quantum key exchange X25519MLKEM768 with X25519 as the fallback. Existing pins stay valid.
- Deleted points are overwritten in the database file and its write-ahead log, and a database written by an older hub is rewritten once.
- After an area deletion the hub keeps the time ranges of the removed points (no coordinates), so a later fix is never joined by a line across the cleared area. Area deletions made before this update kept no such record; delete such an area again after updating.
- A request body must arrive within 15 seconds, or the hub answers 408 `request_timeout`.
- Docker: a loopback publish (`TRACKEX_PUBLISH_ADDRESS=127.0.0.1`) now works.
- Managed recovery (experimental in 1.0): `status`, `devices` and `revoke` work on a managed hub, and `revoke` can run while the hub serves. A managed hub holds its history when its database has lost a revocation or pairing.
- Database schema 17 (1.0.1 was 12).

### Changed

- Diagnostics is hidden everywhere except test installs.
- GPX import accepts files up to 25 MB, and up to 50 MB when previewed together (it was 200 MB a file).
- **Fix** on **Location is not set up** now asks for Location.

### Fixed

- A point held back by a deletion no longer stops the other points in its batch from uploading.
- Points not yet uploaded are clipped to an area you deleted, even when they were read before the deletion, so no line crosses the cleared area.
- A GPX file that is refused no longer uses up the 50 MB preview allowance.
- The Days total keeps the miles unit when it is empty.
- A late Watch fix clears every affected day on the hub, and a Watch gap is kept when the next point is on another day.
- The Watch is never sent a zone list the phone has not confirmed.

## [1.0.1] - 2026-12-02

### Added

- Managed recovery for the hub, an optional mode (a `[recovery]` section) for restoring a hub from backup without serving a rolled-back history, with `trackex-hub recovery` commands and `migrate` for managed hubs. If a hub cannot prove its history, Days and the day view say **History is held**.
- Watch gaps: where the Watch drops a fix inside a zone it records a gap with no position, and the hub never draws a line across the zone (`POST /v1/ingest/watch-gaps`).
- "Try with Sample Data" routes its trips along real roads with Apple Maps when online, and with built-in routes offline.

### Changed

- Watch points keep their own identity through upload and upgrade. The Watch asks for its permissions when tracking is turned on, and a normal suspension while armed no longer raises an alert.
- Uploads that fail briefly keep their place in the queue. Location events held while the app starts are replayed at their own times, and the store opens off the main thread.
- The hub reads decimal numbers in uploads exactly.

### Corrected

- The 1.0.0 entry below listed a period filter on the Map. There never was one: the Map shows your whole history.

## [1.0.0] - 2026-11-29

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

[1.0.2]: https://github.com/magrathean-uk/trackex/compare/v1.0.1...main
[1.0.1]: https://github.com/magrathean-uk/trackex/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/magrathean-uk/trackex/commits/main
