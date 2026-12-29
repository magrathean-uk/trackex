# Upgrade, back up and uninstall

## Upgrade

Before upgrading, [back up the hub](#back-up) and check that the copy is readable. Keep it separately from the running service. On an ordinary hub, an automatic snapshot before a schema change requires [`backup_before_upgrade = true`](configuration.md#backup_before_upgrade). `trackex-hub init` writes that line into a new configuration, but `setup` leaves an existing configuration alone, so a configuration made by an earlier version may not have it. An omitted setting means it is off, and so is `false`. The hub keeps the newest three automatic snapshots in `pre-upgrade/` beside the database. Keep your configuration and certificate so your phones stay paired.

Do not rely on the automatic snapshot alone: take the manual copy first and [check it](#check-the-schema-and-the-copy).

If you use `[recovery]`, take a witnessed snapshot before upgrading and follow [Managed schema upgrades](#managed-schema-upgrades). Startup alone leaves history on hold until the offline migration succeeds.

| Hub | Upgrade |
| --- | --- |
| pipx | `pipx upgrade trackex-hub`, then `trackex-hub setup` (it restarts the hub on the new version) |
| Mac app | Download and check the new DMG, quit Trackex Hub, drag the new app over the old one in Applications and open it. It restarts a running hub on the new version. |
| Debian | `sudo apt install ./trackex-hub_<new version>_<arch>.deb` (the service restarts; config and data stay). |
| Docker | Unpack the new kit, copy your `.env` into it, then start the hub from the new kit. If you loaded the new image with `docker load`, use `docker compose up -d --no-build`. To build the image, use `docker compose up -d --build`. The `trackex-hub_trackex-hub` volume carries over. |

Read `RELEASE.txt` for the version. There are no automatic updates; to find out about a new version, watch the release list for the repository and see [Downloads](README.md#downloads) for what each release contains. A new version can reach PyPI before the other installs, or alone: [Choose an install](README.md#choose-an-install) shows the newest version of each.

### Check the schema and the copy

The schema is the number of the database layout. Hub 1.0.0 is at schema 10, 1.0.1 at 12 and 1.0.2 and 1.1.0 at 19, and 1.2.0 at 20 (the store mark). A hub built from the current source is at 23. The step to 23 builds the lines and summaries of some days again where an area was deleted before; no stored point changes. Schema 17 was an intermediate step that no release shipped. Use the commands for [your install](cli.md#status); the examples here use the plain `trackex-hub`.

1. Before changing anything, with the hub still installed, run `trackex-hub status`. `schema_version` is the database and `schema_latest` is what this hub writes. Note both.
2. Take the manual copy with `trackex-hub backup --out <dir>` (see [Back up](#back-up)). It prints the file's path. Check that it opens and is at the schema you noted: `sqlite3 <copy> 'PRAGMA integrity_check; PRAGMA user_version;'` must print `ok` and that number. Do not go further until it does.
3. Upgrade the package. On a new hub, run `trackex-hub status` before it serves: a `schema_version` below `schema_latest` is a migration that is still to run. (`setup` starts the new hub straight away, so for pipx run `status` from the old install before step 3.)
4. After the upgrade, `status` must show `schema_version` equal to `schema_latest`. If you set `backup_before_upgrade = true`, `pre-upgrade/` now holds a snapshot at the old schema; open it as in step 2. With the setting omitted or `false` there is none, and your manual copy is the only one.

What each start does:

| Start | What it does | What `status` shows |
| --- | --- | --- |
| Ordinary hub, `serve` (the service) | Takes the snapshot if asked for, applies each pending migration in its own transaction, then serves | `state: migrating` and `running: false` until `schema_version` equals `schema_latest`, then `running: true`. Do not stop a hub that is migrating. Hubs before 1.2.0 say `running: true` from the start |
| Ordinary hub, `trackex-hub migrate` | The same snapshot and migrations without serving. It needs the hub's address free, so stop the service first | `running: false` |
| Managed hub (`[recovery]`) | Does not migrate when it starts. History stays held, with a message naming `trackex-hub migrate`, until the offline [managed migration](#managed-schema-upgrades) succeeds | `schema_version` is `null`, because `status` leaves the database to the service, and `state` is `not_ready` while the history is held |

A hub that holds history is a managed hub that cannot prove it. An ordinary hub has no such state.

If an ordinary upgrade stops partway (a power cut, or the service stopped during start), the database is at a schema between the old and the new one, because each migration commits on its own. Nothing is half-applied inside a step. Start the hub or run `trackex-hub migrate` again and it carries on. A migration that fails reports the error and leaves the database at the step before it. Each attempt that still has a migration to run takes another snapshot when `backup_before_upgrade = true`, and until the upgrade succeeds the hub keeps the newest snapshot at each schema version, so the one from before the upgrade stays. Once it has succeeded, only the newest three are kept. Keep your manual copy as well.

A hub refuses to open a database at a newer schema than it supports, and changes nothing in the file:

```text
trackex-hub: database schema version 23 is newer than this hub supports (20)
```

That happens after an upgrade you then undo, or if you point an older hub at a newer database. Do not edit the schema number or delete the file. Install the newer hub again. To go back to the older version you must restore a copy from before the upgrade, and the [restore rules](#restore) apply: that copy lacks everything recorded or deleted since, so keep it offline until you have accounted for those from independently surviving history.

## Back up

Your hub holds the uploaded history. Back it up somewhere else so you can recover it if the hub fails. `trackex-hub backup --out <dir>` writes a consistent snapshot, `trackex-<UTC time>.sqlite`, while the hub runs. Do not copy the live database file itself: a copy taken mid-write can be unusable.

Also keep a copy of the certificate and key beside the database (`trackex-hub-cert.pem` and `trackex-hub-key.pem`) and of `config.toml`, kept as private as the data. Phones pin that certificate. It preserves transport trust after recovery, and losing it means every phone has to pair again. A hub with a paired phone does not start without both files: it names the missing one. Put it back, or run `trackex-hub new-identity --yes` if it is gone for good ([cli.md](cli.md#new-identity)).

The nightly commands below end with `--keep 14`, which leaves the newest 14 snapshots in that folder. Without it every snapshot stays, and each is a full copy of the database. Hubs up to 1.2.0 do not know `--keep`: leave it out there. `trackex-hub status` shows the time of the last backup as `last_backup`; look at it now and then, because a schedule that stopped working says nothing.

**pipx**

```sh
mkdir -p ~/Backups/trackex
trackex-hub backup --out ~/Backups/trackex
```

The data folder is `~/Library/Application Support/Trackex Hub/` on macOS and `~/.local/share/trackex-hub/` on Linux; copy its `*.pem` files and `config.toml` beside the snapshots. For a nightly snapshot on Linux add `15 3 * * * $HOME/.local/bin/trackex-hub backup --out $HOME/Backups/trackex --keep 14` to your crontab (`crontab -e`). On macOS use [the schedule for a Mac](install-mac.md#back-up-every-night) with the path that `command -v trackex-hub` prints.

**Mac**

```sh
mkdir -p ~/Backups/trackex
"/Applications/Trackex Hub.app/Contents/MacOS/trackex-hub" backup --out ~/Backups/trackex
```

Time Machine then keeps the snapshots. For a nightly snapshot see [Back up every night](install-mac.md#back-up-every-night). The data folder is `~/Library/Application Support/Trackex Hub/`.

**Debian**

The command runs as the `trackex-hub` user, so the folder must be its own:

```sh
sudo install -d -o trackex-hub -g trackex-hub -m 0700 /var/backups/trackex-hub
sudo trackex-hub backup --out /var/backups/trackex-hub
```

For a nightly snapshot, add `15 3 * * * /usr/bin/trackex-hub backup --out /var/backups/trackex-hub --keep 14` to root's crontab (`sudo crontab -e`), and copy that folder and `/var/lib/trackex-hub/*.pem` off the machine.

**Docker**

```sh
docker compose exec hub trackex-hub backup --out /var/lib/trackex-hub/backups
mkdir -p ./backups
docker compose cp hub:/var/lib/trackex-hub/backups/. ./backups
docker compose cp hub:/var/lib/trackex-hub/trackex-hub-cert.pem ./backups/
docker compose cp hub:/var/lib/trackex-hub/trackex-hub-key.pem ./backups/
docker compose cp hub:/var/lib/trackex-hub/config.toml ./backups/
```

For a nightly snapshot, add this line to the crontab of the user that runs Docker, with the folder of the kit, and copy the folder off the machine as above: `15 3 * * * cd /path/to/kit && docker compose exec -T hub trackex-hub backup --out /var/lib/trackex-hub/backups --keep 14`.

### Restore

The current backup command produces a historical SQLite copy. If it predates a confirmed deletion, the deleted history can reappear in Days or on the map when the copy is served, including to a newly paired phone. A matching certificate or a successful SQLite check cannot establish that the copy includes all later deletions and visits. Keep an unverified copy offline, preserve the original database and its sidecar files, and use a separate private working copy for inspection. Leave the restored copy offline if you cannot verify continuity from independently surviving history. Repeating a broad area delete against a restored database can remove later visits.

What the phone repairs by itself after a restore. A hub from this version adds a `Trackex-Store-Mark` header (`<instance>.<count>`) to history reads and delete replies. The instance is made once in the database file and the count only rises while that database lives, so a restart changes neither. When a phone sees another instance, or a lower count, than the one it saw confirm its deletions, it treats the hub as restored: it keeps every deletion it had confirmed hidden in summaries, Days, map tracks, tiles and day detail, queues each of those deletions to the hub again, and stops hiding them only when the hub confirms them under the new mark. After the deletions it sends every point it still stores again, so the days since the backup return to the hub. Points inside a zone you have now are left out, and the hub ignores points it already holds. The same happens when you pair with a hub whose database is new. History recorded after a deletion stays visible on the phone. An older hub sends no mark and behaves as before.

What it cannot repair. The phone notices only a mark that moved backwards or changed, so a restored copy that new deletions (from this or another phone) have already taken past the phone's last count before the phone reads again goes unseen until you restart from a verified copy. Deleted history that the phone no longer holds (for example a deletion made from another phone that this phone never saw confirmed) comes back from an old snapshot. History recorded after the snapshot comes back only from a phone that still stores it. A restore with no deletion since the backup leaves the mark unchanged, so the phone does not notice it: choose **Send History Again** in **Settings > Upload details** then. A deletion sent again carries the time of the first one (`before_ms`), so it removes only what was recorded before that moment; visits recorded and uploaded after the first deletion stay on the hub. If you deleted the same day or area more than once, the latest of those cutoffs is used. Tile reads carry no mark, so a map drawn from tiles alone follows once Days or a track read has seen it. A managed hub uses its own recovery identity instead and ignores all this.

For an independently verified recovery copy, stop all hub processes before replacing files. For pipx, `trackex-hub setup --uninstall` keeps the data. If it reports an additional system service, follow its stop command and check that `systemctl is-active trackex-hub-<user>.service` reports `inactive` or a missing unit. In the Mac app choose **Stop Hub**. For Debian use `sudo systemctl stop trackex-hub` and verify it is inactive. In Docker use `docker compose stop hub`. Check for a hub launched separately in a terminal as well.

#### A day deleted before it began

A day counts as begun once it has started at UTC+14, the earliest time zone. A deletion of a later day is sent without `before_ms` for as long as the day has not begun, including again after a restore, so the hub removes the whole day. A request that is sent, or sent again, once the day has begun carries the time you deleted it. What was recorded on the day since then stays.

This also keeps points of that day that a wrong device clock dated after your deletion, if the hub holds them: from before a delete that reaches it late, or from a restored copy. That includes points your phone removed when you deleted the day. The phone does not store or upload those same fixes again, but it cannot remove them from the hub without also risking real history. If you see them, delete that day again after the time they are dated: the new deletion removes them, together with everything else recorded on the day up to then.

A hub that sends no store mark gets no `before_ms`, so a delete that reaches it after the day has begun removes the whole day, including anything another device has already uploaded for it. Send pending deletions before the day begins, or upgrade the hub first. The same applies to a request sent just before the day begins that the hub only processes afterwards.

#### Put the copy back

Put back only a verified copy. Three things decide whether the hub starts on it:

- The live database moves aside together with its `-wal` and `-shm` files. Left beside another database they can damage it. The commands below keep all of them in a folder named `replaced-` and the time, so nothing is lost if you chose the wrong copy.
- The copy takes the live database's name, `trackex.sqlite` in the data folder. If `database` in your `config.toml` names another path, use that one.
- The copy belongs to the user that runs the hub, and nobody else can open it (mode 0600). With another owner the hub stops with `unable to open database file`.

On a new computer, install the hub first, so that its folder and service exist. There, or whenever the certificate is lost, also put back the `*.pem` files you kept with the copy, or every phone has to pair again; each block has the command.

In each block, set `copy` to your own file. Stop before the step that starts the hub, and [check the paired phones](#check-the-paired-phones). At the end `status` must show `"running":true`. A copy at an older schema is upgraded by that start.

**pipx**, on Linux. On macOS use `data="$HOME/Library/Application Support/Trackex Hub"`.

```sh
copy=~/Backups/trackex/trackex-20260101T000000Z.sqlite
data="$HOME/.local/share/trackex-hub"
old=~/Backups/trackex/replaced-$(date +%Y%m%dT%H%M%S)
trackex-hub setup --uninstall
mkdir -p -m 0700 "$old"
mv "$data"/trackex.sqlite* "$old"/
install -m 0600 "$copy" "$data/trackex.sqlite"
```

For the certificate: `install -m 0600 ~/Backups/trackex/trackex-hub-*.pem "$data"/`. Then check the paired phones, and start the hub:

```sh
trackex-hub setup
trackex-hub status
```

**Mac**: choose **Stop Hub** in the app, run the pipx block above without its `trackex-hub setup --uninstall` line and with the macOS `data` path, then choose **Start Hub**.

**Debian**

```sh
copy=/var/backups/trackex-hub/trackex-20260101T000000Z.sqlite
old=/var/backups/trackex-hub/replaced-$(date +%Y%m%dT%H%M%S)
sudo systemctl stop trackex-hub
sudo install -d -o trackex-hub -g trackex-hub -m 0700 "$old"
sudo sh -c "mv /var/lib/trackex-hub/trackex.sqlite* '$old'/"
sudo install -o trackex-hub -g trackex-hub -m 0600 "$copy" /var/lib/trackex-hub/trackex.sqlite
```

For the certificate: `sudo install -o trackex-hub -g trackex-hub -m 0600 <folder>/trackex-hub-cert.pem <folder>/trackex-hub-key.pem /var/lib/trackex-hub/`. Then check the paired phones, and start the hub:

```sh
sudo systemctl start trackex-hub
sudo trackex-hub status
```

**Docker**

Do not use `docker compose cp` for this: it makes the file root's, and the hub, which runs as uid 10001, cannot open it. A one-off container of the hub's own image writes the copy into the volume as the right user. Run this in the folder with `compose.yaml` and `.env`:

```sh
copy=./backups/trackex-20260101T000000Z.sqlite
docker compose stop hub
docker compose run --rm -T --entrypoint sh hub -euc '
  umask 077
  cd /var/lib/trackex-hub
  cat > trackex.sqlite.restore
  old=replaced-$(date +%Y%m%dT%H%M%S)
  mkdir "$old"
  for f in trackex.sqlite trackex.sqlite-wal trackex.sqlite-shm; do
    if [ -e "$f" ]; then mv "$f" "$old"/; fi
  done
  mv trackex.sqlite.restore trackex.sqlite
' < "$copy"
```

For the certificate, the same way, one file at a time:

```sh
for f in trackex-hub-cert.pem trackex-hub-key.pem; do
  docker compose run --rm -T --entrypoint sh hub -euc "umask 077; cat > /var/lib/trackex-hub/$f" < "./backups/$f"
done
```

Then check the paired phones, and start the hub:

```sh
docker compose start hub
docker compose exec hub trackex-hub status
```

When you are sure the restored hub is the right one, delete the `replaced-` folder: it holds a full copy of your history. In Docker it is in the volume: `docker compose exec hub sh -c 'rm -r /var/lib/trackex-hub/replaced-*'`.

#### Check the paired phones

A backup also holds the pairings as they were when it was taken, and an ordinary hub accepts them again:

- **A phone you revoked after the backup is active again.** Its old key gives access to the whole history until it expires. With the copy in place and the hub still stopped, run `trackex-hub devices`, then `trackex-hub revoke <device-id>` for every phone you have revoked, lost or given away since. In Docker, where the hub is stopped, use `docker compose run --rm hub devices` and `docker compose run --rm hub revoke <device-id>`.
- **A phone that you still use may have to pair again.** If it renewed its key or paired after the backup, the copy does not know its key and Trackex says **Pairing expired**. Make an invitation and use **Pair Again** ([pairing.md](pairing.md)).

#### Managed recovery

This section is for hubs that use the optional `[recovery]` configuration ([configuration.md](configuration.md#recovery)). A normal home hub does not, and the backup and restore steps above, with the check of the paired phones, are all it needs. The commands are listed in [cli.md](cli.md#recovery).

**Managed recovery is experimental**. It holds history rather than serve a rolled-back copy, but it does not catch everything: a rollback can still revive a pairing, revocation or rotation made in the moment between its database commit and its credential record (for example a crash there), and anything older when `authority` is restored together with the database volume. Keep ordinary backups as well.

The [recovery contract](../api/restore-recovery.md) uses a private journal with an independently protected current authority. The `[recovery]` configuration names three private canonical directories, each with its own role:

| Root | Holds | Rollback domain |
| --- | --- | --- |
| `journal` | the active database and its working journal | the database volume; a provider or filesystem snapshot restore rolls both back |
| `authority` | the current independent checkpoint (`authority.json`) and credential record (`credentials.json`) | outside the database volume and its backups |
| `deltas` | accepted input deltas, with the coordinates of every uploaded point, also of points you delete later, and `records/`, a write-once copy of every journal record named by its hash | outside the database volume |

Use distinct directories and keep `authority` and `deltas` off the database volume and out of its snapshot set.

The packaged service and container can write only their state directory, so give a managed hub write access to the other roots, owned by the service user with private permissions. On Debian, run `sudo systemctl edit trackex-hub` and add `[Service]` with `ReadWritePaths=<authority> <deltas>` (and `<journal>` when it is outside `/var/lib/trackex-hub`). In Docker, mount each root as its own volume or bind mount in `compose.yaml` (the commented example there), owned by uid 10001 with mode 0700, and name the container paths in the config. Without this the witness lock cannot be opened and the history stays held.

A pairing, rotation or revocation whose `credentials.json` record cannot be written, or not within 15 seconds (a hung disk), fails (the request gets "history unavailable" and hands out no bearer; `trackex-hub revoke` exits non-zero). `revoke` refuses to run when the database does not prove against the configured `authority`, and, while the hub serves, when the configured `authority` is not the one the hub holds (`serving.lock`, which a copy cannot hold), so point it at the serving hub's config. A managed hub also holds its history when the database has lost a revocation, a redeemed invitation or a rotation that `credentials.json` recorded, or when `deltas/records/` holds history newer than the restored authority and journal: a revoked phone or a deleted day would otherwise come back. Put back the current database and authority. For a lost revocation, staging and activating a restore also clears the hold, because activation invalidates every grant. `trackex-hub status`, which the container healthcheck runs, works for a managed hub: it asks the hub itself, so a hub that holds its history says `"state":"not_ready"` and the container is reported as unhealthy, and it leaves the database to the service. Back up `deltas` (including `records/`) with the ordinary backups, never older than the newest witnessed package you would stage from, and keep an independently retained current copy of `authority` for host loss. After a rollback of the database volume, the stale database is held; `recovery stage` and `recovery activate` rebuild the journal from the rolled-back copy plus `deltas/records/` up to the current authority and replay to the exact current history under the same recovery identity. A missing or altered record (every record in `records/` is checked, including those the rolled-back journal already holds), or a record the current authority does not cover (for example an older `authority.json` put back), holds staging. So does a working journal that records history beyond the current authority, as when `authority` and `deltas` are restored from before a settled deletion: restore both to at least the journal's revision, never older. The hub logs a warning when it starts, and `trackex-hub recovery status` prints it, when replay records or input files that the history should have are missing from `deltas`. `trackex-hub recovery snapshot` writes missing records again and gives you a package that needs none of the missing input files.

On a new empty managed hub, stop the service and run `trackex-hub recovery enrol --fresh`. To enrol an existing unmanaged history, stop the hub, run `trackex-hub migrate`, and take a separate backup with `trackex-hub backup`. Configure `[recovery]` with private, separate roots, then run `trackex-hub recovery enrol --existing <verified-baseline.sqlite>` using that backup. The command checks the integrity and full logical history of both databases before enrolment; it preserves paired devices, invitations and existing secrets. Take a `recovery snapshot` before relying on volume rollback. If enrolment is interrupted, run `trackex-hub recovery settle` first; if it holds with no `recovery_state` row, move the witness files and `.authority.json-*` / `.journal.json-*` temps aside and repeat `enrol --existing`. To take a witnessed backup while the service is stopped, run `trackex-hub recovery snapshot <backup-directory> <name>`. Keep the manifest and SQLite image together. Preserve the authority and the `deltas` directory independently. The snapshot command also completes `deltas/records/` from the verified journal, so after upgrading a managed hub enrolled before this store existed, take one snapshot before relying on a volume rollback.

Deleting a day or an area does not remove its points from `deltas`, because a restore from an older package needs those files. To remove them, stop the service, take a new witnessed snapshot after the deletion and run `trackex-hub recovery prune-deltas <backup-directory>/<name>` with it. It removes every input file that only older packages need; packages from before that snapshot can then no longer be staged, so keep the new one. Older packages and your backups of `deltas` still hold the points until you delete them.

For a restore, stop the service and keep an unmodified copy of the old database and any sidecars. If the active file is missing, place a private working copy at its configured path while the service is stopped. Stage from the original witnessed backup package under a separate private directory outside the journal. Use the matching certificate and key for same-trust recovery.

```sh
trackex-hub recovery stage <backup-directory>/<name> <stage-directory> <new-name>
trackex-hub recovery activate <stage-directory>/<new-name>/staged.sqlite
trackex-hub recovery status
```

Activation reserves a new generation, invalidates old invitations and grants, and settles the independently verified copy. A stopped or interrupted activation can be checked with `trackex-hub recovery resume-activation`. The managed hub settles an interrupted history revision itself when it starts and before the next request: it finishes the revision when the database holds it, or aborts the unacknowledged prepare when the database still holds the exact previous revision, and the phone's retry then runs again. Offline, `trackex-hub recovery settle` finishes an interrupted history revision when its exact durable outcome and replay evidence survive, and `trackex-hub recovery abort-prepare` aborts one whose database still holds the exact previous revision and history. If the database volume itself was lost while a revision or an activation was unfinished, neither command can prove it. Put any older copy of the database at its path, then stage and activate a witnessed package as above: `recovery stage` completes the interrupted upload or deletion from the evidence in `authority` and `deltas`, or says that it leaves it out, and an unfinished activation is replaced by the new one under a higher generation. If either command reports a hold, keep the service's data paths closed and preserve the evidence. After a successful activation, start the managed hub and generate a new invitation for the recovery-aware phone. Keep unverified copies out of older hubs, which lack managed admission. When the restored hub works, delete the stage directory with any hidden `.replay-*` directory in it: each holds a full copy of the history (`recovery stage` names the ones an interrupted run left). A working journal that is there but cannot be read, or holds no record, also stops staging and activation; make it readable for the user that runs the hub instead of removing it.

#### Managed schema upgrades

A managed hub does not change its schema when it starts. After upgrading the hub package, stop the service and run `trackex-hub migrate` before starting it again; until then its history stays held with a schema message naming the command. Take a witnessed snapshot first if you want a restore point (`trackex-hub recovery snapshot`); a package from before the upgrade still stages afterwards.

Under `[recovery]`, `migrate` holds the database lock, the configured address and the witness lock, so it refuses while the hub runs. It then:

1. Settles an interrupted revision left by an earlier stop, as the service does at start (it finishes the revision when the database holds it and aborts the prepare when the database still holds the exact previous revision).
2. Proves the journal against the current authority and the database marker and full logical digest. A failed proof changes nothing and leaves the hub held.
3. Runs every pending migration in one SQLite transaction and checks the logical digest after each one. It must be unchanged, unless that migration declares its exact digest transform. Any other change rolls the whole upgrade back. The database stays at its old schema and revision with its proof intact, and the command reports which migration changed the history.
4. Publishes the upgrade as one witnessed revision with a migration receipt, through the same prepare, commit and settle steps as any other revision. The recovery identity, generation, paired devices, invitations and hub secret are kept, so phones and Watches stay paired and keep their caches.

If the command is interrupted, run `trackex-hub migrate` again: it settles the interrupted revision first and then finishes the upgrade. `trackex-hub recovery settle` and `trackex-hub recovery abort-prepare` work as for any other interrupted revision. If the database already holds the upgrade, a starting service settles it as well. A run with nothing pending changes nothing.

#### Version 1 managed histories

Pre-release builds of the managed recovery hub bound the history with a version 1 logical digest. This release proves only version 2. A managed hub that finds a version 1 history refuses to start and names `trackex-hub recovery reenrol-v1`, including when it would otherwise settle an interrupted revision. On the previous schema it holds with a schema message instead, and `trackex-hub migrate` then names `trackex-hub recovery reenrol-v1`. Re-enrol it offline:

1. Stop the hub as above. Keep a private copy of the database with its sidecars and of the `authority`, `journal` and `deltas` directories.
2. Run `trackex-hub recovery reenrol-v1`. It proves the version 1 journal against the authority and that the database is exactly its witnessed state. For an interrupted revision, that state is the revision or its predecessor, whichever the database holds. It then keeps the old files beside the new ones as `authority.v1.json` and `journal.v1.json`, and enrols the same history under a new recovery identity at generation 0, revision 0. If the database differs in any way, it refuses and changes nothing; keep the service's data paths closed and preserve the evidence. If the re-enrolment is interrupted, run `trackex-hub recovery settle`. If that reports a hold, restore the copies from step 1 and repeat this step.
3. Run `trackex-hub migrate` (see Managed schema upgrades). On a version 1 history it refuses and names step 2.
4. Take a new witnessed snapshot with `trackex-hub recovery snapshot`. Earlier backup packages belong to the archived chain and cannot be staged against the new identity.
5. Start the hub. Paired phones stay paired and treat the new identity like a restore.

## Uninstall

| Hub | Keep the data | Delete everything |
| --- | --- | --- |
| pipx | `trackex-hub setup --uninstall`, then `pipx uninstall trackex-hub` | `trackex-hub setup --uninstall --delete-data`, then `pipx uninstall trackex-hub` |
| Mac app | menu > **Remove Hub Service**, then drag the app to the Bin | menu > **Delete Hub and Data** (asks first), then drag the app to the Bin |
| Debian | `sudo apt remove trackex-hub` (config and data stay in `/etc/trackex-hub` and `/var/lib/trackex-hub`) | `sudo apt purge trackex-hub` deletes the config, all your history and the `trackex-hub` user |
| Docker | `docker compose down` (the volume stays) | `docker compose down -v` deletes the volume with all your history; then `docker image rm trackex-hub:local trackex-hub:<version>` |

Deleting the data cannot be undone. Take a backup first.

## If it does not work

See [troubleshooting.md](../guides/troubleshooting.md#the-hub-will-not-start). A hub that stops at start with a message naming `trackex-hub migrate` or `trackex-hub recovery reenrol-v1` is describing a managed-recovery step above.
