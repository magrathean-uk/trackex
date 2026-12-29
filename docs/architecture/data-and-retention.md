# Data and retention

This page lists every place Trackex keeps data, how long it stays there, and how to delete it. Nothing expires on its own: your history stays until you delete it. Magrathean UK Ltd, which publishes Trackex, receives none of your history, zones or hub details. It does receive crash reports and anonymous usage counts, which wait on the iPhone in the two places listed below. The [privacy notice](../../PRIVACY.md) covers what the app reads and sends.

## What is stored where

### On the iPhone

| Data | Where | How long |
| --- | --- | --- |
| Recorded points (phone and Watch), imported points | The app's local database, under iOS data protection | Until you delete the day, the area or the import, reset Trackex or delete the app |
| The outbox (points and deletions not yet confirmed by the hub) | The same database | Until the hub confirms each batch or deletion |
| History read back from the hub (days, routes, tiles) | A cache in the app's storage | Replaced as the hub's history changes. What you delete is taken out of the saved days and routes at once, and the saved tiles go the next time the map loads. Past 400 saved days or 100 MB, the days you opened longest ago go first. Saved days and routes are removed once the hub is known to use managed recovery. Everything goes with Reset Trackex or with the app |
| Deletion records (which day, area or import you deleted) | The same database | Kept, so that a late upload or a cached reply never brings deleted points back |
| Keys of deleted points timed at or after their deletion (a device clock that ran ahead): time, source and local date, and whether an area was deleted, no position | The same database | Kept, so that the same point sent again, also by a reinstalled Watch, is not stored |
| The hub's bearer token | The Keychain, this device only, never synchronised | Until it is rotated, revoked, removed by Reset Trackex or replaced through pairing |
| Zones (name, centre and radius of each, with the time of its last change) | The app, plus a copy in the Keychain that iCloud Keychain synchronises when you have it on | Until you delete the zone in the app or reset Trackex. A deleted zone leaves a marker without its name or place, until Reset Trackex |
| Diagnostic log | A file in the app's storage | Capped at 4 MB per file with up to four older files; the oldest is dropped first. Never uploaded automatically; a log you choose to share has coordinates and zones removed |
| Errors from opening the database: time and error code | A file beside the database, at most 50 lines | Moved into the diagnostic log the next time the database opens |
| A damaged database you set aside with **Start a New History** | Folders named `damaged-` and the time, beside the database | Until you reset Trackex or delete the app |
| Usage counts not yet sent: that the app was opened that day, whether a Watch and a hub are paired, a range of how many days of history there are | `Application Support/MagratheanTelemetry` | Sent the day after, or dropped after seven days, except the note that the app was opened for the first time, which waits until it is sent; removed by Reset Trackex |
| A crash report not yet sent | The crash reporter's folder `MagratheanTelemetry/com.magrathean.trackex` in the app's caches | Until it is sent; removed by Reset Trackex, and when Magrathean stops the reports |

Points inside a zone are dropped as they are recorded, so they are never stored.

Deleted points are overwritten, not just unlinked: the app zeroes the freed space in its database file. The first start after the update that added this also rewrites the database once, if it is no larger than 128 MB. In a larger one, or while the iPhone has no room for the copy, points deleted before the update can stay in the file's free space until new points reuse it. An iPhone backup made before the deletion still holds the points.

#### In backups of your iPhone

iCloud Backup, and a backup you make on a computer, include the app's database: every point on the phone, the outbox, the deletion records and your zones. They also include the small file that holds where the current recording stands. This is on purpose. A point that has not reached the hub exists only on the phone, and leaving the database out would lose it with the phone. The history read back from the hub, prepared uploads and diagnostic logs are left out, and the hub's token does not work on another phone.

- **iCloud Backup** is encrypted, but Apple holds the key unless you turn on Advanced Data Protection. With it on, the backup is encrypted end to end. (iCloud Keychain, with its copy of your zones, always is.)
- **A backup on a computer** can be read by anyone who can read that disk, unless you choose to encrypt it.
- **A deletion or Reset Trackex does not reach backups made earlier.** They keep the points and zones until newer backups replace them or you delete them, and restoring one brings them back to the phone.

To leave Trackex out of iCloud Backup, open the iPhone's Settings, tap your name, then **iCloud** > **iCloud Backup**, choose this iPhone's backup and turn off Trackex in the list of apps. The iPhone asks whether to delete what is already saved there. After that, points still waiting for the hub are lost if the phone is lost.

### On the Apple Watch

| Data | How long |
| --- | --- |
| Points recorded while the iPhone was absent | Until the iPhone acknowledges the batch they were sent in |
| Zones, received from the iPhone | Replaced each time the iPhone sends them |
| A few saved positions the Watch uses to decide when to take over: where it was when it last heard from the iPhone, where it last measured movement from, and the last points of a trip. The first two are saved even while the Watch is only Armed. A position inside a zone is never saved | Replaced by the next heartbeat, movement or trip; erased with Reset Trackex |
| Diagnostic log, which includes location details for the fixes the Watch kept | On the Watch; never uploaded automatically |

The Watch never uploads to the hub. What a lost Watch gives away is in the [security model](security-model.md#what-a-stolen-token-or-phone-gives).

### On the hub

All of it is in one SQLite database (default `/var/lib/trackex-hub/trackex.sqlite` for the Debian package; see [Configuration](../hub/configuration.md) for the others) and the files beside it.

| Data | How long |
| --- | --- |
| Every uploaded point: time, coordinates, altitude, accuracy, speed, direction, source and an install identifier | Until you delete it |
| Day routes, day summaries and map tiles built from the points | Rebuilt whenever a day changes; they hold nothing the points do not |
| Deleted keys: install identifier, time and source of each deleted point, no coordinates | Kept, so the same point uploaded again is dropped |
| Deleted areas: install identifier and the first and last time of each run of points an area deletion removed, no coordinates | Kept, so a late fix from the same stretch is never joined by a line across the cleared area. Area deletions made before 1.0.2 left no such record |
| Watch gaps: install identifier and time of a Watch fix left out because it lay in an area you deleted, no position | Kept, so the route is never joined across that area. A line that would cross a zone is broken on the iPhone before it is uploaded and needs no such record |
| Paired devices: name, a hash of the bearer, pairing and expiry times | Kept, also after revocation (shown as `revoked` by `trackex-hub devices`) |
| Invitations: a hash of each code, its expiry and when it was used | Kept; a used, cancelled or expired invitation cannot be used again |
| A random secret used when rotating bearers | For the life of the database |
| The TLS certificate and key (`trackex-hub-cert.pem`, `trackex-hub-key.pem`) | For the life of the hub. While a phone is paired, a missing one stops the hub from starting instead of being replaced. `trackex-hub new-identity` makes a new pair and keeps what is left of the old one beside it, renamed |
| Pre-upgrade snapshots in `pre-upgrade/`, when `backup_before_upgrade = true` | The three newest are kept; older ones are deleted. Until an upgrade has succeeded, the newest one at each schema version stays as well |
| Backups you make with `trackex-hub backup --out <dir>` (or `trackex-hub recovery snapshot` on a managed hub) | Wherever you put them, until you delete them. `backup --keep <n>` deletes the oldest in its folder beyond `<n>`. The time of the last backup is kept in `last-backup` beside the database |
| With managed recovery only: the proof files in the `authority` and `journal` directories named in `[recovery]`. They hold install identifiers and times of deleted points, no coordinates | Kept for the life of the history; see [Maintenance](../hub/maintenance.md#managed-recovery) |
| With managed recovery only: the `deltas` directory, with every uploaded batch as it arrived, coordinates included | Kept, **also after you delete the points**, until you take a new recovery snapshot and run `trackex-hub recovery prune-deltas` with it |

Deleted points are overwritten, not just unlinked: the hub zeroes the freed space in the database file and its write-ahead log, and rewrites a database an older hub wrote once, so a deleted point's coordinates cannot be read out of the file. Backups and snapshots you made before the deletion still hold the points, and so does the `deltas` directory of a hub with managed recovery.

The database is not encrypted at rest. See the [security model](security-model.md).

The hub's log has one line per `/v1/` request: the method, the route, the status, any error code, the duration and the first 8 characters of a device id. No coordinates, bodies, tokens or codes. Where the log goes and how long it is kept depends on the install: the systemd journal and Docker's log driver have limits of their own. Where the log is a plain file, as on a Mac, the hub puts the UTC time before each line and, above 10 MB, starts the file afresh and keeps one previous file, `hub.err.log.1`.

## Deleting data

Day and area deletions and import undos apply on the iPhone at once. The outbox sends them to the hub in order with the uploads ahead of them. If the hub cannot be reached, the deletion waits and the deleted points stay hidden in the app. Routes and day totals from the hub do not say which import a point came from. Until the hub confirms an undo, the map therefore leaves out every route from the same kind of import on the days concerned, and Days shows their figures as **Updating**.

If the hub is later restored from a backup, the iPhone sends its confirmed deletions again, each limited to what was recorded before you first asked. A date that had not started anywhere when you deleted it is deleted whole if it still has not started. Once it has, the request is limited to your first request too, so that the restored hub can keep wrongly dated points from that date.

### Delete one day

1. Open the day from the Days tab.
2. In the day's details, tap **Delete This Day**.
3. Confirm with **Delete**.

You can also use Settings > **Delete a day** and pick the date. The day then shows "Deleted on the hub" once the hub confirms it.

### Delete the points inside an area

1. Add a zone around the area (Settings > **Zones**).
2. When Trackex asks "Delete or keep the points inside this zone?", tap **Delete Points**. **Keep Points** leaves the points stored but hidden while the zone exists.

The app first reports how many points it removed on the phone and that it is waiting for the hub, then how many the hub removed. The zone also stops new points being recorded there.

### Undo an import

Each GPX file or Health run that stored points is listed under "Recent imports" on the import screen, with **Undo Import**. Undo removes only the points that import added, on the phone and on the hub. See [Import and export](../guides/import-and-export.md).

### Delete everything

1. Tap **Reset Trackex** at the bottom of iPhone Settings. It erases the apps' data, the hub pairing and the iCloud Keychain copy of your zones, then returns to Welcome. If the Watch is out of reach, Trackex keeps the erase request until it can deliver it. The request and its receipt contain no recorded history. The iPhone also keeps the random install identifiers of the Watches it has heard from, so that a second Watch that was not in use at the reset is refused and erased when it next connects. A short reset log (step names, outcomes and error codes, no personal data) stays on the iPhone until the next reset so a failed step can be diagnosed; if a step fails, the failure screen names it with its error code. See [Reset Trackex](../guides/import-and-export.md#reset-trackex).
2. On the hub computer, remove the hub with its data. The "Delete everything" column in [Maintenance](../hub/maintenance.md#uninstall) lists the commands for each type of install. For pipx, run the following commands.

   ```sh
   trackex-hub setup --uninstall --delete-data
   pipx uninstall trackex-hub
   ```

3. Delete any backups and snapshots you made with `trackex-hub backup`.
4. Delete older [backups of the iPhone](#in-backups-of-your-iphone), in iCloud and on a computer: they still hold what was on the phone.

Deleting the hub's data cannot be undone. Take a backup first if you might want the history later.

If something does not work, see [Troubleshooting](../guides/troubleshooting.md).
