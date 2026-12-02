# Upgrade, back up and uninstall

## Upgrade

Before a new version changes the database, the hub saves a copy of it in `pre-upgrade/` beside the database and keeps the newest three. Your config, certificate and paired phones carry over; nothing needs pairing again.

| Hub | Upgrade |
| --- | --- |
| pipx | `pipx upgrade trackex-hub`, then `trackex-hub setup` (it restarts the hub on the new version) |
| Mac app | Download and check the new DMG, quit Trackex Hub, drag the new app over the old one in Applications and open it, then choose **Stop Hub** and **Start Hub** so the new hub runs. |
| Debian | `sudo apt install ./trackex-hub_<new version>_<arch>.deb` (the service restarts; config and data stay). |
| Docker | Unpack the new kit, copy your `.env` into it, then start the hub from the new kit. If you loaded the new image with `docker load`, use `docker compose up -d --no-build`. To build the image, use `docker compose up -d --build`. The `trackex-hub_trackex-hub` volume carries over. |

Read `RELEASE.txt` for the version. There are no automatic updates; to find out about a new version, watch the release list for the repository and see [Downloads](README.md#downloads) for what each release contains.

## Back up

Your hub holds the uploaded history. Back it up somewhere else so you can recover it if the hub fails. `trackex-hub backup --out <dir>` writes a consistent snapshot, `trackex-<UTC time>.sqlite`, while the hub runs. Do not copy the live database file itself: a copy taken mid-write can be unusable.

Also keep a copy of the certificate and key beside the database (`trackex-hub-cert.pem` and `trackex-hub-key.pem`) and of `config.toml`, kept as private as the data. Phones pin that certificate. It preserves transport trust after recovery, and losing it means every phone has to pair again.

**pipx**

```sh
mkdir -p ~/Backups/trackex
trackex-hub backup --out ~/Backups/trackex
```

The data folder is `~/Library/Application Support/Trackex Hub/` on macOS and `~/.local/share/trackex-hub/` on Linux; copy its `*.pem` files and `config.toml` beside the snapshots. For a nightly snapshot on Linux add `15 3 * * * $HOME/.local/bin/trackex-hub backup --out $HOME/Backups/trackex` to your crontab (`crontab -e`).

**Mac**

```sh
mkdir -p ~/Backups/trackex
"/Applications/Trackex Hub.app/Contents/MacOS/trackex-hub" backup --out ~/Backups/trackex
```

Time Machine then keeps the snapshots. The data folder is `~/Library/Application Support/Trackex Hub/`.

**Debian**

The command runs as the `trackex-hub` user, so the folder must be its own:

```sh
sudo install -d -o trackex-hub -g trackex-hub -m 0700 /var/backups/trackex-hub
sudo trackex-hub backup --out /var/backups/trackex-hub
```

For a nightly snapshot, add `15 3 * * * /usr/bin/trackex-hub backup --out /var/backups/trackex-hub` to root's crontab (`sudo crontab -e`), and copy that folder and `/var/lib/trackex-hub/*.pem` off the machine. Old snapshots are not deleted for you.

**Docker**

```sh
docker compose exec hub trackex-hub backup --out /var/lib/trackex-hub/backups
docker compose cp hub:/var/lib/trackex-hub/backups ./backups
docker compose cp hub:/var/lib/trackex-hub/trackex-hub-cert.pem ./backups/
docker compose cp hub:/var/lib/trackex-hub/trackex-hub-key.pem ./backups/
```

### Restore

The current backup command produces a historical SQLite copy. If it predates a confirmed deletion, the deleted history can reappear in Days or on the map when the copy is served, including to a newly paired phone. A matching certificate or a successful SQLite check cannot establish that the copy includes all later deletions and visits. Keep an unverified copy offline, preserve the original database and its sidecar files, and use a separate private working copy for inspection. Leave the restored copy offline if you cannot verify continuity from independently surviving history. Repeating a broad area delete against a restored database can remove later visits.

For an independently verified recovery copy, stop all hub processes before replacing files. For pipx, `trackex-hub setup --uninstall` keeps the data. If it reports an additional system service, follow its stop command and check that `systemctl is-active trackex-hub-<user>.service` reports `inactive` or a missing unit. In the Mac app choose **Stop Hub**. For Debian use `sudo systemctl stop trackex-hub` and verify it is inactive. In Docker use `docker compose stop hub`. Check for a hub launched separately in a terminal as well.

Use a separate verified database copy with no stale `-wal` or `-shm` from a different database beside it. Preserve the correct owner and private permissions on the database and the matching TLS files. Restart with the verified copy only. For pipx, `trackex-hub setup` starts the service again.

The [planned restore contract](../api/restore-recovery.md) adds an independent recovery journal and a held-history state. Older hubs lack that check. Keep an unverified copy out of their database path.

## Uninstall

| Hub | Keep the data | Delete everything |
| --- | --- | --- |
| pipx | `trackex-hub setup --uninstall`, then `pipx uninstall trackex-hub` | `trackex-hub setup --uninstall --delete-data`, then `pipx uninstall trackex-hub` |
| Mac app | menu > **Remove Hub Service**, then drag the app to the Bin | menu > **Delete Hub and Data** (asks first), then drag the app to the Bin |
| Debian | `sudo apt remove trackex-hub` (config and data stay in `/etc/trackex-hub` and `/var/lib/trackex-hub`) | `sudo apt purge trackex-hub` deletes the config, all your history and the `trackex-hub` user |
| Docker | `docker compose down` (the volume stays) | `docker compose down -v` deletes the volume with all your history; then `docker image rm trackex-hub:local trackex-hub:<version>` |

Deleting the data cannot be undone. Take a backup first.
