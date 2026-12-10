# Trackex 1.0.2 release notes

Trackex 1.0.2 is the version released on the App Store and published in the public repository. These notes cover every change since 1.0.0, including those tagged 1.0.1. The iPhone app, the Watch app and the hub are all version 1.0.2. The full list of what 1.0.0 introduced is in [CHANGELOG.md](../../CHANGELOG.md).

## Upgrading

- **Hub.** Upgrade the hub as [Maintenance](../hub/maintenance.md) describes for your install. On its first start the new hub migrates the database from schema 10 (1.0.0) to schema 13. Back up first: with `backup_before_upgrade = true` the hub takes a snapshot itself; otherwise run `trackex-hub backup --out <dir>` before upgrading. An older hub cannot open the migrated database.
- **App.** Update from the App Store. Your history, zones and pairing stay. You do not need to pair again: the hub keeps its certificate, so the pin is unchanged.
- **Order.** Either order works. Upgrade both to get every change below.
- Check what you downloaded with [Verifying a release](verification.md).

## iPhone app

- New look across every screen, with Title Case buttons, clearer empty and offline states on the map, and progress indicators named for VoiceOver.
- Settings > About > **Source code** opens the public repository.
- Sample data: "Try with Sample Data" shows fictional trips along real streets in San Jose. With a network connection the routes follow Apple Maps; offline they use built-in routes. Nothing is recorded or uploaded while it is on.
- The app opens its database and runs its own migrations off the main thread at launch, and recovers an interrupted database write before checking for migrations.
- Location events held while the app was starting are replayed at their own times.
- An upload that fails briefly keeps its place in the queue and is retried.
- History cannot be shown from an unverified hub copy: if a hub using managed recovery cannot prove its history, Days and the day view show "History is held" instead of a possibly wrong history.

## Apple Watch app

- New look for the Watch app and the complication.
- The Watch asks for its permissions when you turn tracking on.
- Where the Watch drops a fix because it is inside a zone, it now records a gap with no position, and the hub never draws a line across the zone.
- Watch points keep their own identity through upload and upgrade, so distinct points at the same instant are never merged.
- A Watch that suspends normally while armed no longer raises an alert.

How the Watch takes over is in [Watch handover](../architecture/watch-handover.md).

## Hub

- TLS 1.3 only, preferring the hybrid post-quantum key exchange X25519MLKEM768 with X25519 as the fallback. Existing pins stay valid. Tools of your own that talk to the hub must support TLS 1.3.
- Managed recovery, an optional mode configured with a `[recovery]` section, for restoring a hub from backup without serving a wrong or rolled-back history. New commands under `trackex-hub recovery` (`enrol --fresh`, `enrol --existing <baseline>`, `snapshot`, `stage`, `activate`, `resume-activation`, `settle`, `abort-prepare`, `reenrol-v1`, `status`). See [Maintenance](../hub/maintenance.md#managed-recovery) and the [restore recovery contract](../api/restore-recovery.md). A hub without `[recovery]` works as before.
- New route `POST /v1/ingest/watch-gaps` for Watch gaps. With managed recovery, also `GET /v1/history/status` and receipt lookups for deletions and uploads. See [HTTP API](../reference/http-api.md).
- `trackex-hub migrate` on a managed hub proves its history first and records the upgrade as one revision; pairings stay.
- Exact parsing of decimal numbers in uploads, and fuzz and property tests for the request decoders.
- `serde_json` updated past three published advisories.

## Known limits

- After the Watch restarts, open Trackex on the Watch once and tap **Re-arm**; it does not resume by itself.
- While the Watch is armed, watchOS shows the Trackex icon at the top of the watch face. This is the background session that lets it take over; **Stop** on the Watch ends it.
- The hub accepts connections from private addresses on your LAN by default. Do not expose it to the internet; use a VPN to reach it away from home ([Away from home](../hub/away-from-home.md)).

If something does not work after upgrading, see [Troubleshooting](../guides/troubleshooting.md).
