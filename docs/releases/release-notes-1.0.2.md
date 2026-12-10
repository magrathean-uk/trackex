# Trackex 1.0.2 release notes

Trackex 1.0.2 is the hub release published in the public repository and on PyPI. These notes cover every change since 1.0.0, including those tagged 1.0.1. The iPhone and Watch apps in this source are coming to the App Store as version 1.0, which includes every app change below. The full list of what 1.0.0 introduced is in [CHANGELOG.md](../../CHANGELOG.md).

## Upgrading

- **Hub.** Upgrade the hub as [Maintenance](../hub/maintenance.md) describes for your install. On its first start the new hub migrates the database from schema 10 (1.0.0) to schema 17 (1.0.1 was schema 12). Back up first: with `backup_before_upgrade = true` the hub takes a snapshot itself; otherwise run `trackex-hub backup --out <dir>` before upgrading. An older hub cannot open the migrated database.
- **App.** The App Store app will be version 1.0 and works with a 1.0.2 hub. If you run a build of your own from earlier source, install the new build over it: your history, zones and pairing stay, and you do not need to pair again, because the hub keeps its certificate and the pin is unchanged.
- **Order.** Either order works. Upgrade both to get every change below.
- Check what you downloaded with [Verifying a release](verification.md).

## iPhone app

- New look across every screen, with Title Case buttons, clearer empty and offline states on the map, and progress indicators named for VoiceOver. A day has the iPhone's own Back button.
- Map: **Show My Routes** appears when no route is in view and frames your whole history. Lines are thinner when you zoom out, and overlapping routes keep their speed colour. A large history is drawn from the hub's tiles; while the hub has not confirmed a deletion the map says **Your routes come back once the hub confirms the latest change.**, and while your zones are being restored it says **Recording is on hold until your zones are set up. Settings has the details.**
- Day: a ring marks where each trip started and a square where it ended, left out inside zones and deleted areas.
- Settings: the sync counters are inside **Upload details** (**12 waiting**, **3 not sent**). **Hub** has a copyable address and **Unpair**. **Version** replaces **Build**. A **Recording on hold** badge shows while zones are restored. **Fix** on **Location is not set up** asks for Location.
- Settings > About > **Source code** opens the public repository. Diagnostics is hidden outside test installs.
- Zones: new zones start at 25 m or more, in 5 m steps; zones you made earlier keep their radius. **Add Zone Here** opens on your last recorded point, or your region, when there is no fix.
- Pairing leads with **Scan QR Code**; **Paste Invitation** and **Choose Photo** are the fallbacks.
- GPX import takes files up to 25 MB, and up to 50 MB previewed together.
- Sample data: "Try with Sample Data" shows fictional trips along real streets in San Jose. With a network connection the routes follow Apple Maps; offline they use built-in routes. Nothing is recorded or uploaded while it is on.
- The app opens its database and runs its own migrations off the main thread at launch, and recovers an interrupted database write before checking for migrations.
- Location events held while the app was starting are replayed at their own times.
- An upload that fails briefly keeps its place in the queue and is retried.
- History cannot be shown from an unverified hub copy: if a hub using managed recovery cannot prove its history, Days and the day view show "History is held" instead of a possibly wrong history.

## Apple Watch app

- New look for the Watch app and the complication.
- The Watch asks for its permissions when you turn tracking on.
- Where the Watch drops a fix because it is inside a zone, it now records a gap with no position, and the hub never draws a line across the zone.
- The iPhone's Watch page says what the Watch does, and the Watch shows no handover line until there is one.
- Watch points keep their own identity through upload and upgrade, so distinct points at the same instant are never merged.
- A Watch that suspends normally while armed no longer raises an alert.

How the Watch takes over is in [Watch handover](../architecture/watch-handover.md).

## Hub

- TLS 1.3 only, preferring the hybrid post-quantum key exchange X25519MLKEM768 with X25519 as the fallback. Existing pins stay valid. Tools of your own that talk to the hub must support TLS 1.3.
- Managed recovery (experimental in 1.0), an optional mode configured with a `[recovery]` section, for restoring a hub from backup without serving a wrong or rolled-back history. New commands under `trackex-hub recovery` (`enrol --fresh`, `enrol --existing <baseline>`, `snapshot`, `stage`, `activate`, `resume-activation`, `settle`, `abort-prepare`, `reenrol-v1`, `status`). See [Maintenance](../hub/maintenance.md#managed-recovery) and the [restore recovery contract](../api/restore-recovery.md). A hub without `[recovery]` works as before.
- New route `POST /v1/ingest/watch-gaps` for Watch gaps. With managed recovery, also `GET /v1/history/status` and receipt lookups for deletions and uploads. See [HTTP API](../reference/http-api.md).
- `trackex-hub migrate` on a managed hub proves its history first and records the upgrade as one revision; pairings stay.
- Deleted points are overwritten in the database file and its write-ahead log, and a database written by an older hub is rewritten once.
- After an area deletion the hub keeps the time ranges of the removed points (no coordinates), so later lines across the cleared area are broken. Area deletions made before this update kept no record of when the removed points were, so a late fix can still be drawn across an area cleared by an older hub; delete such an area again after updating.
- A request body must arrive within 15 seconds or the hub answers 408 `request_timeout`; the app retries.
- Docker with `TRACKEX_PUBLISH_ADDRESS=127.0.0.1` (or `[::1]`) now works.
- On a managed hub `status`, `devices` and `revoke` work, and `revoke` runs while the hub serves.
- Exact parsing of decimal numbers in uploads, and fuzz and property tests for the request decoders.
- `serde_json` updated past three published advisories.

## Known limits

- Managed recovery is experimental in 1.0: a rollback can still revive a replaced key or a pairing made at the moment of a crash. Keep ordinary backups too.
- After the Watch restarts, open Trackex on the Watch once and tap **Re-arm**; it does not resume by itself.
- While the Watch is armed, watchOS shows the Trackex icon at the top of the watch face. This is the background session that lets it take over; **Stop** on the Watch ends it.
- The hub accepts connections from private addresses on your LAN by default. Do not expose it to the internet; use a VPN to reach it away from home ([Away from home](../hub/away-from-home.md)).

If something does not work after upgrading, see [Troubleshooting](../guides/troubleshooting.md).
