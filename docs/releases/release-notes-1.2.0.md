# Trackex hub 1.2.0 release notes

Hub 1.2.0 is a hub-only release. The iPhone and Apple Watch apps keep their own versions and need no update for it. It was published to PyPI on 19 December 2026: see [Channel evidence](channel-evidence.md). The version 1.1.0 is already on PyPI with different source, so this release has a new number.

## Upgrading

- **Database schema 20.** The hub's database moves from schema 19 to schema 20, which adds the store mark. The hub migrates it when it starts. Managed hubs need an [offline migration](../hub/maintenance.md#managed-schema-upgrades).
- **Snapshot before the upgrade.** With `backup_before_upgrade = true` in the configuration, the hub first writes a snapshot to `pre-upgrade/` beside the database and keeps the three newest. Without that setting it takes none, so make and check your own backup first.
- **No way back without the snapshot.** Hubs 1.1.0 and older cannot open a schema 20 database. They stop with `database schema version 20 is newer than this hub supports (19)`. Keep the snapshot, or your own backup, if you may want to go back, and account for anything recorded after the upgrade before you serve it.
- **Phones.** Your iPhone and Apple Watch apps keep working with older hubs, and with this one. You do not need to pair again. Upgrade the hub to get every change below.
- Check what you downloaded with [Verifying a release](verification.md).

## What changes

- **Restored hubs no longer bring deleted history back.** The hub keeps a store mark (an identity for its database and a count of deleted points) and sends it in the `Trackex-Store-Mark` response header. When a hub is restored from an older copy, the phone notices, keeps the deleted history hidden and sends those deletions again. Older hubs send no mark, and the app copes.
- **Deleting up to a time.** Deleting a day or an area can take an optional `before_ms`, so only points recorded before that moment are removed. Without it, deletion works as before. See the [HTTP API](../api/hub-v1.md).
- **Managed recovery.** Fixes for restoring and activating (#272), and files the hub writes are now private to its user (umask). Managed recovery is still experimental.
- **Status.** `trackex-hub status` says `migrating`, not `running`, until the database is at the current schema (#316).
- **Starting during an upgrade.** `serve` waits for a database that something else holds briefly, instead of stopping.
- **Refusals.** The hub now refuses port 0 and input it should not accept, with a clear message (#6, #10, #126).
- **Backups and the warmer.** Fixes to backups and the tile warmer (#126, #130).

## Known limits

- Managed recovery is experimental: keep ordinary backups too.
- The hub accepts connections from private addresses on your LAN by default. Do not expose it to the internet ([Away from home](../hub/away-from-home.md)).

If something does not work after upgrading, see [Troubleshooting](../guides/troubleshooting.md).
