# Changelog

All notable changes to Trackex are listed here, in the [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) format. From 2026.12.0 the iPhone and Apple Watch apps use calendar versions and the hub keeps its own `MAJOR.MINOR.PATCH` number; see [Versioning](docs/releases/versioning.md).

## [Unreleased]

**Before you upgrade the hub.** It refuses to start, and says why, in cases an older hub let pass:

- `database` in `config.toml` is a relative path. Give the absolute path of the database the hub has used so far.
- In Docker, `TRACKEX_PORT` differs from the port written to the config on the first start. Set it back, or change `bind` in the config to the same port.
- The certificate or its key is missing while a phone is paired. Put the files back from your backup, or accept that every phone pairs again with `trackex-hub new-identity --yes`.

`trackex-hub setup` also refuses to run as root.

### Added

iPhone and Apple Watch apps
- After a hub is restored from an older copy, the phone sends the points it still holds again, and asks again for the deletions and import undos that the copy had lost.
- **Send History Again** in **Upload details** queues every point the iPhone still stores, for a hub that lost history.
- **Send Again** also works for an import undo that the hub refused. If the hub has not confirmed a day deletion and Trackex has set it aside, ask again under **Not confirmed on the hub** or choose **Delete Again** on the day.
- **Start a New History** when the history file on the iPhone is damaged. If the history cannot be opened in the background, a notification says so.
- One notification after a day without an upload, one before a pairing reaches its 180 days, and one when the hub no longer accepts the iPhone. The Settings badge also shows for uploads that have waited a day.
- Settings says when Background App Refresh is off.
- One notice, once, for people who update: from 2027.1.0 the iPhone app sends anonymous crash reports and usage counts, which the App Store notes of that version did not say. It links to the privacy notice.
- A larger zone also asks what to do with the points already inside it, and a question left open returns on the next visit to **Zones**.
- Days: **Go to Date** moves to the nearest recorded day.
- Day: a dot on the map shows the place under your finger on the speed chart.
- Watch: the screen says when the Watch restarted, when the location question was not answered, and that notifications are off. A notification says when only the app ended in the background.

Hub (`trackex-hub`)
- `new-identity` makes a new certificate and key when one of them is lost. What is left of the old pair is kept beside it.
- `invite --cancel` ends every unused invitation. `invite` and `setup` print the certificate's fingerprint, and `invite` says when no hub answers.
- `backup --keep <n>` deletes the oldest snapshots beyond `<n>`, and `status` shows the time of the last backup.
- `export --from <date> --to <date> [--out <file.gpx>]` writes the days of a range as one GPX 1.1 file, with the breaks the phone draws.
- `recovery prune-deltas` removes old input files, which hold the coordinates of deleted points, from a hub with managed recovery.
- Mac app: the menu shows when the hub starts, stops or restarts, and **Quit** waits for it. The **Pair a Phone** window shows the certificate's fingerprint.

### Changed

iPhone and Apple Watch apps, and hub
- A line ends at an impossible jump: two points further apart than 340 m/s could cover in the time. A stray position no longer adds to a day's distance, mean speed or line. The phone and the hub apply the same rule, and the hub rebuilds the affected days once when it is upgraded, so some old days show a shorter distance.

iPhone and Apple Watch apps
- **Pair Again** keeps the current pairing until the new one replaces it. **Unpair** asks the hub to revoke the phone, and says so when the hub did not confirm it.
- The connection test reports only what it could check.
- In the background, new points share an upload that goes out about once a minute.
- Before deleting a day, the iPhone now checks only uploads that could still arrive. This makes the check faster on phones with a long upload history.
- **Up to date** needs a confirmed answer from the hub.
- First run: **Set Up Later** still asks which places to leave out, and **Continue Anyway** goes on when the connection test fails for a hub that is off or out of reach.
- Before pairing, the first half of the hub's certificate fingerprint is shown, not only its start.
- A zone's radius is shown in the units of your region.
- After uploads, Days reads the hub's days at most once a minute.
- Crash reporter sentry-cocoa 9.38.0.
- GPX files are read by Trackex's own reader, in one pass, instead of the CoreGPX package. A file with a document type declaration (`<!DOCTYPE`), with elements more than 100 deep or with a single value above 100,000 bytes is refused.

Hub (`trackex-hub`)
- Building the hub from source needs Rust 1.101. It was 1.89. The wheels on PyPI need no Rust; where none fits your computer, pip builds the hub from source and needs it.
- Installing from PyPI needs Python 3.11 or later. It was 3.9, and both 3.9 and 3.10 no longer get security fixes. With an older Python, pip keeps to hub 1.2.0 or earlier.
- `status` asks the hub itself, and tells a hub that is not ready, one that does not answer and another program on the port apart.
- An upload may take up to two minutes as long as data keeps arriving, for slow connections. It was 15 seconds in all.
- Uploads and sign-in no longer wait while the hub builds map tiles, reads a dense day or deletes an area.
- With `backup_before_upgrade = true`, the snapshots from before an upgrade are kept until the upgrade has succeeded.
- A log that is a plain file, as on a Mac, has the UTC time on each line and starts afresh above 10 MB, with one previous file kept.
- `remove-data` refuses when the config names a database in another folder, also when the hub cannot use that config.
- One cryptography library, AWS-LC, instead of two: the certificate is now made with it too, and `ring` is gone. Existing certificates and pairings stay as they are.
- An unknown command or flag exits with status 2, a failed command with status 1.
- Points dated before year 1 are refused.
- Mac app: **New Code** and closing the window cancel the code that was shown.

### Fixed

iPhone and Apple Watch apps
- Deleted points stay deleted after a refused batch, a lost reply, a late Watch batch or a restored hub, and they are overwritten in the phone's database.
- If the hub refuses a retry, the iPhone now allows up to two minutes after a background upload disappears for its original reply to arrive. A late confirmation during that wait keeps the accepted points out of the list of refused uploads.
- Points from a Watch that was set up again are no longer held back for good. The Watch no longer sends batches again that are already on their way, and it keeps each batch within the size the connection takes. Batches stored earlier that are too large are split, and one unreadable batch no longer holds up the others.
- The Watch now keeps a separate record of the last batch number it issued. This protects new points when an older copy of the queue comes back on its own. On the first launch after this update, the Watch takes a new identifier and keeps the points waiting to be sent.
- A point whose accuracy leaves open whether it is inside a zone is no longer recorded on the iPhone or the Watch, and one still waiting to be sent is not sent.
- When the Watch app ends in the middle of a save, or one of its files is damaged, no line is drawn across the points that were removed or lost, no point is recorded twice, and the other batches still arrive.
- **Reset Trackex** also reaches a second Watch when you next use it, before the iPhone takes any points from it.
- The iPhone app could freeze, and iOS then ended it, when the screen asked whether crash reports and usage counts are allowed at the moment a new answer was being saved.
- The Watch no longer says **All handed over** before it has read its waiting points, or when it cannot read them.
- **Reset Trackex** is final for the usage counts: one still being worked out, or the app opened again during the reset, no longer writes new ones.
- An inaccurate fix no longer makes the Watch leave a zone too early.
- When the iPhone's clock was ahead of the Watch's, an old message from the iPhone, delivered again as the Watch app started, could end a Watch recording. It no longer does.
- A Watch recording that starts after an earlier one was ended by the iPhone stops after 10 minutes without movement, also when the app had restarted during the earlier one and no position arrives.
- After the Watch's clock was set back, points that still had to reach the iPhone could wait until the clock caught up. They are now due within a minute of the next check.
- Watch: when the app is ended right after you stop tracking, the next route starts apart from the last one. When the Watch cannot read its state yet after a restart, zones, **Stop** and turning tracking on are kept and applied as soon as it can; they were lost.
- A delayed location can no longer end a stay before the last sighting there, even after the app restarts.
- Background recording: the circle that notices a departure follows the phone, the alert that tracking stopped no longer depends on the app staying awake, and recording starts again after the location stream goes silent.
- Zones: **Delete Points** deletes only inside the circle its question showed. The result of a deletion is followed when you leave the screen at once, and a reset leaves no question or result of an erased zone behind.
- "Tracking is off" stays when Location is switched off again while the iPhone still handles an earlier change, and "Tracking has stopped" no longer follows a restart that waits for the zones to be restored.
- A 101st zone is refused with a reason. Before, it silently stopped every message to the Watch.
- A zone added on the iPhone reaches the Watch also after the app failed to read its zones once. Until the next launch, the Watch went on getting the old list.
- Settings shows where the history stands without waiting for the Map to open.
- Map: a hub recovery during a zoom no longer leaves the map loading for good, and a large history whose routes wait for the hub to confirm a deletion is no longer reported as empty or complete.
- The map brings routes back as soon as the hub confirms a deletion, and reads once for an upload instead of again a minute later. A day that the hub leaves out of the list for a moment gets its thumbnail back. **Day details** no longer shows figures or speeds while a day is read again, is deleted or cannot be read.
- Days gives the real reason when a read fails, and no longer shows a route it could not read as a day without one.
- Days: a thumbnail no longer says that part of a route is hidden when a deleted area only comes near it, or that a day without a line is hidden.
- Day: when the hub was out of reach, the arrows to the other days could stay away on an iPhone that uses a calendar with lower year numbers, such as an Islamic one.
- Map and Days: map tiles that failed to load are tried again, an interrupted read no longer counts as an answer, and today's line no longer hides earlier visits to the same road.
- Map: a tap and **Show My Routes** go by the lines you can see, and the first view of your routes no longer includes one that was hidden or deleted while the map opened.
- Importing two recordings of the same trip, two Health routes or two GPX files, keeps the first and adds only what the other covers alone. They were joined into one zigzag line, which made the day's distance too long.
- Health routes are filed under the time zone of their workout, not the one the iPhone was in at the import. A route that cannot be read no longer holds up the others.
- Undoing or importing a large file no longer blocks recording while it runs. **Recent imports** marks an import that was cut off, and **Show More** lists up to 100 older imports at a time so they can still be undone.
- The Import screen says when the last automatic Health import failed or is held back, and why.
- A Health import that is cancelled while Trackex looks up which routes it already has ends as cancelled. It was shown as failed.
- GPX files with an unusual or missing version or namespace keep the time zone and fractions of their times, and their speed and course. One point with an unreadable time is left out and counted; next to another program's time it stopped the whole file.
- A GPX time with a comma before its fraction keeps its fraction and time zone. A point whose time zone cannot be read (`+02:00[Europe/Madrid]`, or a space before `+02:00`) is left out and counted; it was stored as if the time were UTC, hours off.
- **Before you import an old GPX file again:** a file whose namespace is not exactly the one of GPX 1.0 or 1.1, or whose times use a comma, was stored without its time zone when its times named one. Imported again, its points are stored a second time, at the right hour. Undoing the old import first, under **Recent imports**, prevents that, but undo is permanent for the times it removes: a recording that lasts longer than its difference from UTC then stays without the points whose right time is one of the old wrong times.
- If a zone or deleted area changes while **Export GPX** is preparing a file, it checks the current rules again before saying there is nothing to export.
- Exported GPX files are deleted from the phone's temporary folder after sharing, and the session log no longer holds positions.
- A place inside a zone just saved cannot return to the iPhone's saved recording state through an older zone list that arrives late, and a later failed save of that state is tried again after 2 seconds, not after up to 5 minutes.

Hub (`trackex-hub`)
- A phone that missed the reply to a key renewal can fetch its new key later, instead of having to pair again. After the first day the old key is good for nothing else.
- A revoked phone cannot finish a request that was already under way.
- `setup --uninstall --delete-data` never deletes the data of a hub that still runs, or of one with managed recovery.
- Managed recovery: a hub can be migrated again after a restore and restored after its database volume was lost, and it says which evidence is missing.
- An area deletion sent again leaves routes recorded since then whole.

### Documentation

- Restore steps for each kind of install, what a backup of the iPhone holds, and which version each install gives you.
- The privacy notice names the iPhone's backups, Apple Maps, the zone names in the iCloud Keychain copy, the switch that is read before an upload, and what a crash report and the usage counts hold.

## [2027.1.0] - 2026-12-19

App Store update (build 8). Build 7, which held only the design change, was withdrawn before release. The hub version is unchanged.

### Added

- Crash reports from the iPhone app go to Magrathean's own crash server (sentry-cocoa sending to a self-hosted GlitchTip) with no user, install or device identifier, no IP address and no locations. It is always on, with no setting in the app; only Magrathean's remote server switch can stop all uploads. The Watch app sends nothing. Anonymous usage counts (opens per day, whether a watch is paired, whether a hub is paired) go to Magrathean's own statistics server (Umami), never a location, zone or route.

### Changed

- iPhone and Apple Watch apps use the system's own controls throughout, in the current Liquid Glass design: Settings, Days, Import, Hub, Upload details, Watch, Licences and Day details are standard grouped lists; buttons, sheets and toolbars are the system's; the controls floating on the map are glass. A day shows its date and readings in the navigation bar, with the day steps and **Day details** in the toolbar at the bottom. First run keeps Back and its progress in the navigation bar. On the Watch, the tracking button is the system's glass button. Nothing about recording or syncing changes.

### Fixed

- First-run Privacy page and the README, FAQ and issue template no longer say the iPhone app has no analytics: they now name the anonymous crash reports and usage counts, and link the full privacy notice. The Privacy page now comes before the Location request.

## [2026.12.0] - 2026-12-16

### Changed

- The iPhone and Apple Watch apps move to calendar versions. 2026.12.0 (build 6) is a version-only App Store update with no feature change. The hub version is unchanged.

## [1.2.0] - 2026-12-19

Hub only, published on PyPI; the Mac app, Debian package and Docker kit stayed at 1.0.2. The apps are unchanged by it. Release notes: [1.2.0](docs/releases/release-notes-1.2.0.md).

### Added

- Hub database schema 20 (the store mark) and the `Trackex-Store-Mark` response header, so a phone can tell when a hub has been restored from an older copy.
- Optional `before_ms` on delete-day and delete-area, to remove only points recorded before that time.

### Changed

- The upgrade takes a snapshot in `pre-upgrade/` first when `backup_before_upgrade = true`. Hubs 1.1.0 and older cannot open a schema 20 database, so keep the snapshot to go back. Phones keep working with older hubs.
- `trackex-hub status` says `migrating`, not `running`, until the schema is current (#316), and `serve` waits for a database held briefly during an upgrade.
- The hub refuses port 0 and invalid input with a clear message (#6, #10, #126).

### Fixed

- Managed recovery fixes (#272) and private file permissions (umask).
- Backup and tile warmer fixes (#126, #130).

## [1.1.0] - 2026-12-15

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
- The 1.0.2 source package includes database migrations through schema 19. Version 1.0.1 used schema 12.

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
