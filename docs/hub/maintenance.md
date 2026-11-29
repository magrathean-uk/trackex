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

Also keep a copy of the certificate and key beside the database (`trackex-hub-cert.pem` and `trackex-hub-key.pem`) and of `config.toml`, kept as private as the data. Phones pin that certificate: restore the same files and they reconnect, lose them and every phone has to pair again.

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

Stop the hub (pipx: `trackex-hub setup --uninstall`, which keeps the data, and `trackex-hub setup` to start it again afterwards; if it prints "the hub also runs as a system service", that service is `trackex-hub-<user>.service` (your login name) and uninstall has not stopped it: run the stop command it prints and carry on only when that command succeeds; Mac app: **Stop Hub**; Debian: `sudo systemctl stop trackex-hub`; Docker: `docker compose stop hub`). Before replacing anything, check that no hub still has the database: `systemctl is-active trackex-hub-<user>.service` (pipx fallback) or `systemctl is-active trackex-hub` (Debian) must print `inactive` or say the unit does not exist, and `ps aux | grep trackex-hub` must show no hub started in a terminal. Replace the database with the snapshot under the database's own name, delete any `-wal` and `-shm` files beside it, put back the certificate and key, keep the owner and the private permissions (Debian: `sudo chown trackex-hub: <file>` and `chmod 600`), then start the hub again. The hub refuses to start on a database or folder that others can read, and says which `chmod` fixes it.

A snapshot does not hold deletions made after it was taken (#216). Restore one older than a deletion and the hub has that history again; the phone, which saw the hub confirm the deletion, shows it again in the day list and on the map (a day's own points stay hidden). The phone cannot tell a restored hub from the one that confirmed the deletion, so it does not send the deletion again by itself, and deleting the same day again on the phone sends nothing new. Restore the newest snapshot, and back up again after deleting anything you want gone for good. If an older snapshot is all there is, you can delete the affected places again on the phone as areas, which are always sent, but an area deletion removes every point inside the circle on every day, not just the day you meant, so keep the circle tight or accept losing other visits there.

## Uninstall

| Hub | Keep the data | Delete everything |
| --- | --- | --- |
| pipx | `trackex-hub setup --uninstall`, then `pipx uninstall trackex-hub` | `trackex-hub setup --uninstall --delete-data`, then `pipx uninstall trackex-hub` |
| Mac app | menu > **Remove Hub Service**, then drag the app to the Bin | menu > **Delete Hub and Data** (asks first), then drag the app to the Bin |
| Debian | `sudo apt remove trackex-hub` (config and data stay in `/etc/trackex-hub` and `/var/lib/trackex-hub`) | `sudo apt purge trackex-hub` deletes the config, all your history and the `trackex-hub` user |
| Docker | `docker compose down` (the volume stays) | `docker compose down -v` deletes the volume with all your history; then `docker image rm trackex-hub:local trackex-hub:<version>` |

Deleting the data cannot be undone. Take a backup first.
