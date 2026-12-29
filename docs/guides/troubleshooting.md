# Troubleshooting

For each hub command, the prefix depends on how you installed the hub: none for pipx, `sudo` for Debian, `docker compose exec hub` for Docker, and the path inside the app for the Mac app ([cli.md](../hub/cli.md#how-commands-find-the-config)). The examples show the bare command.

If nothing here helps, ask for help ([SUPPORT.md](../../SUPPORT.md)) and say what you tried. Never attach coordinates, location history, hub databases or backups, pairing codes, certificate keys or screenshots of the map.

## Quick check

Run this on the hub computer:

```sh
trackex-hub status
```

```text
{"version":"1.2.0",...,"running":true,...,"devices_active":1}
```

| You see | Meaning | Go to |
| --- | --- | --- |
| `"running":true` and `"devices_active":1` | The hub is up and holds a pairing. The number includes pairings that have expired, so run `trackex-hub devices`: your phone must say `active` | `active`: [Nothing uploads](#nothing-uploads). `expired`: [Pairing expired](#pairing-expired-or-the-certificate-changed) |
| `"running":false` and `"state":"migrating"` | The hub is applying a database upgrade: wait, do not stop it, and read status again | This page, after a minute |
| `"running":false` and `"state":"port_taken"` | Another program holds the hub's port: what answers there does not have this hub's certificate | [The hub will not start](#the-hub-will-not-start), the row about port 8443 |
| `"running":false` and `"state":"no_answer"` | The port is open but the hub does not answer on it yet: it is starting, or another program holds the port | Read status again after a minute, then [The hub will not start](#the-hub-will-not-start) |
| `"running":false` and `"state":"not_ready"` | The hub answers but cannot serve the history, for example while a managed history is held | The hub's log ([The hub will not start](#the-hub-will-not-start)) |
| `"running":false` and `"state":"stopped"` | Nothing answers on the hub's port | [The hub will not start](#the-hub-will-not-start) |
| `"devices_active":0` | No phone is paired | [Pairing fails](#pairing-fails) |
| `"certificate_names_host":false` | The certificate was made for another host. Pairing still works | [away-from-home.md](../hub/away-from-home.md) |
| An error such as `cannot read config` | The command cannot find the config | Run `trackex-hub setup` if the hub was never set up; otherwise pass `--config <path>` ([cli.md](../hub/cli.md)) |

## Pairing fails

Trackex tells you why. Match the message:

| Message | Fix |
| --- | --- |
| **This invitation was already used or has expired.** | Make a new one: `trackex-hub invite --qr`. A QR code lasts 15 minutes, and works once |
| **The hub cannot be reached.** or **Hub unreachable** | The phone must be on the same Wi-Fi as the hub, or on your VPN. See [The phone cannot reach the hub](#the-phone-cannot-reach-the-hub) |
| **Local Network is off** | iPhone Settings > Privacy & Security > Local Network > Trackex, then try again |
| **The hub's certificate does not match the invitation.** | Make a new invitation. If it keeps happening, something else answers at that address, or the hub's certificate was replaced |
| **Too many attempts. Wait a minute and try again.** | The hub makes a source address wait after repeated wrong codes. A correct, unused invitation always works after the wait |
| **That is not a Trackex invitation.** or **This is not a Trackex invitation. Paste the whole line your hub printed** | Scan the QR code from `trackex-hub invite --qr`, or paste the entire line, braces included |
| **This is too long to be a Trackex invitation.** | Paste only the line the hub printed |
| **The camera is restricted** or **The camera could not start** | Use **Paste Invitation**, or **Choose Photo** with a screenshot of the QR code |
| **A newer pairing replaced this one.** | You paired twice. Use the newest |
| **Couldn't save the pairing.** | Try again. If you restart Trackex, make a new invitation |
| **The hub answered unexpectedly.** | Try again, and update the hub and the app if either is out of date ([versioning](../releases/versioning.md)) |

The terminal says the QR code is too narrow: widen the window, or run `trackex-hub invite` without `--qr` and paste the line.

## The phone cannot reach the hub

1. On the hub computer, run `trackex-hub status`. It must say `"running":true`. If not, see [The hub will not start](#the-hub-will-not-start).
2. The phone must be on the same network as the hub. Guest Wi-Fi networks often block devices from each other.
3. The hub's address must be the one the phone paired with. Phones connect to the address in their pairing. If the computer got a new address, give it a fixed one (a DHCP reservation on your router), [change the hub's config](#hub-questions) to it, then pair again.
4. A firewall on the hub computer must allow the port (8443 unless you changed it) from your LAN. On Debian with `ufw`: `sudo ufw allow from 192.168.1.0/24 to any port 8443 proto tcp`. On a Mac, choose **Allow** when it asks about incoming connections. Check System Settings > Network > Firewall > Options.
5. iPhone Settings > Privacy & Security > Local Network > Trackex must be on.
6. Away from home the hub is reachable only through a VPN ([away-from-home.md](../hub/away-from-home.md)). When points have been waiting for ten minutes, Trackex says **Cannot reach your hub.** and what to check: that the hub is on and the iPhone is on the same network, or your connection and your VPN. Nothing is lost: the points stay on the phone. After a day without an upload, one notification says so and Settings shows a badge. If the iPhone does not accept a notification about the hub or the pairing, for example while notifications are off, Trackex tries again when you next open it, for as long as the reason lasts.
7. On a Mac running the hub, it must not sleep. Turn on **Keep Mac Awake While Hub Runs** in the Trackex Hub menu.

**Settings > Hub > Test Connection** runs three checks and says which fails: **Hub reachable**, **Pairing accepted**, **History readable**.

## Pairing expired or the certificate changed

| Trackex says | Why | Fix |
| --- | --- | --- |
| **Pairing expired**, **Expired or removed on the hub** | The phone's key expired (30 days without use, or 180 days after pairing), or you revoked it with `trackex-hub revoke` | Make an invitation and use **Pair Again** (Settings > Hub, or the Map's **Pair Again** card) |
| **Hub certificate changed**, **The hub's certificate changed** | The hub has a new certificate, for example after you deleted its data folder without a backup | Pair again. Your history on the hub is untouched; if you restored a backup, restore the `*.pem` files with it and this does not happen ([maintenance.md](../hub/maintenance.md#back-up)) |

For the last two weeks of the 180 days the Map and the **Hub** row in Settings say so, and one notification reminds you.

**Pair Again** keeps the old pairing until a new one replaces it. **Unpair**, on the same page, asks the hub to revoke the phone's access and removes the pairing from the phone. If the hub does not answer, the page says so: remove the phone on the hub with `trackex-hub revoke`. Your history on the hub stays.

## Nothing uploads

1. Open **Settings > Upload details**. The row on the Settings page already says how things stand (**12 waiting**, **3 not sent**, **1 deletion waiting** or **Up to date**). Inside, **From Apple Watch** counts what the Watch has not handed over yet, **On this iPhone** counts what waits for the hub, and **Last upload** says when the hub last took some.
2. If points are waiting and **Last upload** is old, the hub is not reachable: [The phone cannot reach the hub](#the-phone-cannot-reach-the-hub).
3. If **Not sent** shows, Trackex has set aside points or operations that it could not send or confirm. The **Not sent** group lists **Points** and **Operations** with the **Hub reason**. **Send Again** sends the points, and a refused import undo, once more. If it keeps failing, update the hub and the app. When Trackex says **This iPhone is still holding back** points instead, the hub refused nothing: it has managed recovery and has not proved that it can accept them. A deletion of a day or an area that was set aside without the hub's confirmation counts under **Operations** and is never sent again, and points in an area you deleted stay held for good, so with only those there the button is off. A day can be deleted again from the same page: see [A deletion the hub has not confirmed](#a-deletion-the-hub-has-not-confirmed).
4. If **Deletions waiting** is above zero, they are waiting for the hub and are applied in order.
5. Uploads run in the background and can lag. Open the app, wait a minute, and look again.

### The hub lost history

After you restored an older backup of the hub, the days since then are missing there, but the iPhone still stores the points it recorded, received from the Watch or imported. Trackex notices most restores and sends them again by itself. If days are still missing, open **Settings > Upload details** and choose **Send History Again**. The hub ignores points it already has. Points you deleted and points in your zones are left out. A hub with managed recovery does not take points twice, so the button is not there.

## The Map or Days is empty

- **No recorded days yet.** Nothing is recorded or uploaded yet. Check **Settings** says **Recording**, and see [Nothing uploads](#nothing-uploads).
- **Showing saved history**, **Showing saved days**, **Offline: showing cached history**. The phone is showing its saved copy because it cannot reach the hub. Fix the connection.
- **Hub history is held during recovery.** The hub is restoring or checking its history, and will not serve it until that finishes ([maintenance.md](../hub/maintenance.md#managed-recovery)). Managed recovery is experimental.
- **History is held until ...** A hub with managed recovery could not be asked, so the phone shows nothing it cannot check. The sentence says what is missing: the connection to the hub, or the pairing.
- **Map history could not be loaded.** Choose **Try Again**.
- A **Pair** card: the phone is not paired.
- Your own zones are cut out of the map, so a day spent only in zones draws nothing.

## Trackex could not open its data

The screen shows an error code; quote it when you ask for help. Trackex records nothing it can keep until the history opens. If that happens in the background, one notification says **Trackex cannot save**.

- **Try Again** is enough when the iPhone was short of storage: free some first.
- When the screen says that **the history file on this iPhone is damaged**, trying again does not help. **Start a New History** moves the damaged file aside and opens an empty one. Your pairing stays, your days come back from the hub, and recording waits until your zones are back from iCloud Keychain or you choose to start without them. If Trackex is ended while it moves the files, it finishes the move at the next start, before it opens anything. Points that had not reached the hub are only in the file that was moved aside, and Trackex has no way to read it. Deletions the hub had not confirmed are not sent, so check those days and delete them again. Reset Trackex removes the damaged file.
- **Reset Trackex** on that screen erases everything on the iPhone and starts from Welcome ([import-and-export.md](import-and-export.md#reset-trackex)).

## Recording and permissions

| Settings says | Fix |
| --- | --- |
| **Stopped: Location is set to While Using** | Choose **Fix**, then Location > Always |
| **Stopped: Location is off** | Choose **Fix**, then turn Location on, choose Always and turn on Precise Location |
| **Stopped: Precise location is off** | Choose **Fix**, then turn Precise Location on |
| **Stopped: Location is not set up** | You skipped the permission at first run. Choose **Fix** |
| **Stopped: Recording is paused** | Choose **Fix**. It re-arms tracking |
| **Recording on hold** | Nothing is recorded yet. Trackex is waiting for zones from iCloud Keychain or for your choice in the **Restoring zones** or **Places to leave out** card ([zones-and-privacy.md](zones-and-privacy.md#after-a-reinstall)) |
| **Not started** | Tracking has not started on this iPhone. Open Trackex and look again |
| **Starting**, **Waiting for a location** or **Location received** | Nothing to fix yet: no point has been saved since tracking started. Go outside or move a little |
| **No location received** | Tracking restarted but no location arrived. Choose **Fix** again, or check Location in the iPhone's settings |
| **Background App Refresh is off. Recording may not resume by itself.**, or **Recording** but trips are missing until you opened Trackex | Turn on iPhone Settings > General > Background App Refresh, for the iPhone and for Trackex. While it is off, iOS may not start Trackex again after closing it in the background |

Trackex can tell you if recording stops: allow notifications (**Settings > Stop alerts**). It does not record at all in sample data mode.

Background recording uses battery: continued use of GPS running in the background can decrease battery life.

## The Apple Watch

| Symptom | Fix |
| --- | --- |
| The Watch screen says **Paused**, with **Watch restarted. Not tracking.** | Open Trackex on the Watch and choose **Re-arm** ([apple-watch.md](apple-watch.md#after-the-watch-restarts)) |
| A Watch notification says **Tracking paused** | The app ended in the background, for example after an update. Open Trackex on the Watch; it carries on by itself |
| **Tracking off** | Choose **Turn On Tracking** |
| **Allow location in Settings**, **Choose Always for background tracking**, **Turn on Precise Location** | Fix the location setting on the Watch |
| **Allow location to record** | The location question was not answered. Choose **Stop**, then **Turn On Tracking** to see it again |
| **Allow notifications in Settings** | Allow notifications for Trackex on the Watch, so the re-arm reminder can reach you |
| iPhone: **Not heard from the watch for N hours. It may not be tracking.** | Open Trackex on the Watch. A Watch that is armed and still is quiet on purpose |
| iPhone: **Sent, not yet saved** is above zero | The Watch sent points the phone has not saved. Open the iPhone app |
| The Trackex icon at the top of the watch face | The system shows it while the armed Watch holds its location session. **Stop** ends it |
| The Watch did not record a walk | It records only when the phone is absent. See how takeover works ([apple-watch.md](apple-watch.md#what-it-does)) |

## Sample data will not start

- **Sample data is only for a new phone. This one is paired or already holds history.** The sample is offered on a fresh install only.
- **Your Apple Watch is set to record. Stop tracking on the watch, then try again.** Choose **Stop** on the Watch.

To leave sample data, see [sample-data.md](sample-data.md#leave-it).

## Import, export and deletion

| Symptom | Fix |
| --- | --- |
| Health shows no routes | Check iPhone Settings > Health > Data Access & Devices > Trackex. Routes inside your zones are left out, and the preview counts them as **Dropped in zones** |
| **Health is locked** | Unlock the phone and try again |
| **Zones or deleted days changed since the preview, or Trackex could not check them** | A Health import stopped, either because they changed or because Trackex could not read them. The message says whether nothing or nothing more was imported, and what was already imported is kept. Preview again to check the counts |
| **Zones or deletions changed since the preview** | A GPX import stopped. Check the new counts and choose **Import** again |
| **Imports are off while sample data is shown** | Leave sample data first |
| A GPX file imports nothing | It may be a duplicate (importing twice adds nothing), inside your zones, or in an area you deleted |
| **Nothing to export** | Every point of the day is inside your zones or in areas you deleted. Try another day |
| **No GPX file could be made** | Something went wrong while making the file. Nothing was shared. Try again |
| A GPX file is refused as too big, or left out of a set | A file can be up to 25 MB and the files you preview together up to 50 MB. Split the file, or choose fewer files at a time |
| A deleted day is still on the hub | **Deletions waiting** in **Upload details** shows it waiting. The hub applies deletions in order when it is reachable, so keep Trackex installed until it does: removing the app first loses the pending deletion and the hub can return that history after a reinstall. If nothing is waiting and the hub has not confirmed it, see [A deletion the hub has not confirmed](#a-deletion-the-hub-has-not-confirmed) |

### A deletion the hub has not confirmed

Trackex sets a deletion aside when the hub refuses it, or when the phone cannot send it safely, for example after the hub's history changed. The day says that the hub has not confirmed the deletion, and **Upload details** counts it under **Not sent**, as an operation. Trackex does not send that deletion again by itself. The day stays removed from the phone. Treat it as possibly still on the hub until a deletion is confirmed.

To ask the hub again:

1. Update the hub and the app.
2. Choose **Delete Again** if the day is still open, or open **Settings > Upload details**, where **Not confirmed on the hub** lists each such day, and tap **Delete** with the day's date.
3. Confirm. Each confirmation makes a new deletion, and the list keeps the day only if that one is set aside too.

An unconfirmed deletion of an area is not in that list. To ask for it again:

1. Open **Settings > Upload details** and wait until nothing is waiting. The next step erases points the hub has not taken.
2. Use [Reset Trackex](import-and-export.md#reset-trackex), set up your zones again and pair again. The points come back from the hub.
3. Delete the area again.

## The hub will not start

Look at the log first.

| Install | Where the log is |
| --- | --- |
| pipx on Linux | `journalctl --user -u trackex-hub -e` |
| pipx on Linux, when `setup` gave you a `sudo` command and the hub runs as a system service | `sudo journalctl -u trackex-hub-<user>.service -e` |
| pipx on macOS, Mac app | `~/Library/Logs/Trackex Hub/hub.err.log` (the Mac app's menu: **Open Hub Log**) |
| Debian | `journalctl -u trackex-hub -e` |
| Docker | `docker compose logs hub` |

Common causes:

| The log says | Fix |
| --- | --- |
| `invalid config`, `refusing bind address`, `advertise_host is required` | A rule in the config. Fix the line it names ([configuration.md](../hub/configuration.md)) |
| `... is in use by another trackex-hub process` | Another hub holds the database. Stop it, or look for a leftover one started in a terminal |
| Address already in use (port 8443) | Another program holds the port. Quit it, or change the port in `bind` in `config.toml` ([configuration.md](../hub/configuration.md#where-the-file-is)), run `trackex-hub setup` (pipx) or restart the hub, and pair the phones again. In Docker change `TRACKEX_PORT` in `.env` to the same port as well (before the hub's first start `.env` alone is enough), then run `docker compose up -d hub`: `docker compose restart` does not apply `.env`. `setup --port` is ignored once a config exists |
| `trackex-hub-cert.pem is missing` or `trackex-hub-key.pem is missing` | The certificate or its key is gone, and paired phones trust only that pair. Put both files back from your backup, private to the hub's user, and start the hub. If they are gone for good, run `trackex-hub new-identity --yes`, start the hub and pair every phone again |
| `refusing to start: ... is open to other users` | The data folder or database is readable by others. Run the `chmod` command it prints |
| `... is not available yet ... retrying every 2 s` | The address in `bind` does not exist yet (a VPN that has not come up). The hub keeps trying |
| A schema message that names `trackex-hub migrate` | A managed hub needs `trackex-hub migrate` after an upgrade ([maintenance.md](../hub/maintenance.md#managed-schema-upgrades)) |
| A message naming `trackex-hub recovery reenrol-v1` | An older managed history needs one offline step ([maintenance.md](../hub/maintenance.md#version-1-managed-histories)) |
| Docker: `TRACKEX_PUBLISH_ADDRESS` is not set, or is not a private address | Set it in `.env` to the host's private LAN address ([install-docker.md](../hub/install-docker.md)) |
| pipx on Linux: systemd is not running | Under WSL2, turn systemd on ([install-pipx.md](../hub/install-pipx.md#wsl2-notes)) |
| `command not found` for `trackex-hub` | Open a new terminal after `pipx ensurepath` |

Then run `trackex-hub setup` again (pipx): it checks the service and starts it if it stopped.

## Hub questions

- **I changed the hub's address.** Phones keep the address they paired with. Give the computer a fixed address. When it has a new one, change `bind` (keep the port) and `advertise_host` in `config.toml` together, because the hub refuses an address it does not listen on, then restart the hub and pair again. If `bind` is `0.0.0.0` or `[::]`, only `advertise_host` changes; in Docker also change `TRACKEX_PUBLISH_ADDRESS` in `.env`.
- **A slow connection keeps failing to upload.** The hub waits as long as an upload keeps arriving, up to two minutes. When nothing arrives for 15 seconds, or the two minutes are over, it answers 408 `request_timeout` and the app sends the same upload again later. A very weak link (a congested VPN) is the usual cause.
- **I upgraded the hub and the phone says the pairing is fine but history is slow.** The first start after an upgrade may migrate the database. Give it a minute. Before a schema change the hub saves a copy in `pre-upgrade/` ([maintenance.md](../hub/maintenance.md#upgrade)).
- **I want a phone off the hub.** `trackex-hub devices`, then `trackex-hub revoke <device-id>`.
- **Backups.** [maintenance.md](../hub/maintenance.md#back-up).
