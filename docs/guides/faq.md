# Frequently asked questions

## Basics

**Do I need a hub?**
To keep and see your history, yes. The hub is a small server you run on a computer at home ([hub overview](../hub/README.md)). Without one you can still look around with [sample data](sample-data.md).

**Is there an account, or a Trackex cloud?**
No. Trackex has no account, no cloud of ours, no advertising and no tracking. Your phone sends your history to your hub and nowhere else. The iPhone app also sends anonymous crash reports and usage counts to Magrathean, never your location or routes. See the [privacy notice](../../PRIVACY.md).

**What does it cost?**
The app is free, with no in-app purchases. The hub is free software under the GNU Affero General Public License version 3. The source is at <https://github.com/magrathean-uk/trackex>.

**What do I need?**
An iPhone with iOS 26.4 or later, and a computer at home that stays on: a Mac, a Linux machine, or a Windows PC with WSL2. An Apple Watch (watchOS 26.4 or later) is optional. There is no Android app.

**Which hub install should I choose?**
The pipx install is the shortest and works on Mac and Linux. The Mac app suits a Mac with no terminal. The Debian package suits an always-on Debian or Ubuntu machine or a Raspberry Pi. Docker suits a machine that already runs containers. See [getting-started.md](getting-started.md).

**Do the app and the hub need the same version?**
No. The app and the hub have separate version numbers. Keep both up to date ([versioning](../releases/versioning.md)).

## Recording

**How does Trackex record with the phone locked?**
It has Always location permission, which iOS requires for background recording. Trackex asks for While Using first, then Always, with Precise Location on ([zones-and-privacy.md](zones-and-privacy.md#permissions)). Continued use of GPS running in the background can decrease battery life.

**Does it record when I have no signal, or the hub is off?**
Yes. Points stay on the phone until the hub confirms them, and upload when it is reachable again.

**Can I pause recording?**
There is no pause button. Put places you never want recorded in a [zone](zones-and-privacy.md). Turning Location off in the iPhone's settings stops recording, and Trackex then says **Stopped** and can alert you.

**How do I keep my home out of the history?**
Add a zone over it: **Settings > Zones** ([zones-and-privacy.md](zones-and-privacy.md#add-a-zone)). Points inside a zone are dropped on the phone before upload.

**What are the colours on the map?**
Speed, in five bands: walk, run, cycle, drive and fast, plus amber for no speed recorded ([iphone-app.md](iphone-app.md#the-speed-key)). The words are typical speeds only.

## Apple Watch

**Does the Watch need the phone?**
The Watch records on its own when the phone is left behind, then hands its points to the phone, which uploads them. It needs the paired iPhone app ([apple-watch.md](apple-watch.md)).

**Why is the Trackex icon at the top of my watch face?**
Armed, the Watch holds a background location session so it can take over by itself. watchOS shows the app's icon at the top of the face while that runs. **Stop** on the Watch ends it.

**After I restart my Watch, nothing records.**
Open Trackex on the Watch once and choose **Re-arm** ([apple-watch.md](apple-watch.md#after-the-watch-restarts)).

**Is a walk counted twice if the phone and the Watch both recorded it?**
No. The hub hides a Watch point within 120 seconds of a phone point.

## The hub

**Who can reach my hub?**
Only private addresses: loopback, your home network, Tailscale (100.64/10) and IPv6 unique local or link-local addresses. A connection from anywhere else is closed before the TLS handshake. It accepts devices on your LAN by default. The phone pins the hub's own certificate when it pairs ([hub overview](../hub/README.md#ground-rules)).

**How do I use it away from home?**
Use a VPN into your home network: Tailscale or WireGuard ([away-from-home.md](../hub/away-from-home.md)). Never forward a router port to the hub or put a proxy in front of it. Without a VPN nothing is lost: the phone keeps its points and uploads them when it is home.

**Where is my data?**
On the hub, in a SQLite database in its data folder, and on your phone. The phone keeps the points it recorded or imported until you delete them, use Reset Trackex or delete the app. The hub's data folder is private to the user that runs the hub ([install-pipx.md](../hub/install-pipx.md#where-things-are)).

**How do I back it up?**
`trackex-hub backup --out <folder>`, and keep the certificate and key too ([maintenance.md](../hub/maintenance.md#back-up)). Losing the certificate means every phone must pair again.

**How do I move the hub to another computer?**
Install the hub there, restore from a verified backup with the same certificate and key, and start it ([maintenance.md](../hub/maintenance.md#restore)). If the address changes, pair the phones again. A phone may also have to pair again if the backup is older than its current key, and a phone you revoked after the backup must be [revoked again](../hub/maintenance.md#check-the-paired-phones) before the hub starts.

**How do I update the hub?**
[maintenance.md](../hub/maintenance.md#upgrade). There are no automatic updates.

**How do I remove a phone?**
`trackex-hub devices`, then `trackex-hub revoke <device-id>` ([pairing.md](../hub/pairing.md#paired-devices)).

## Your data

**What can I import?**
Apple Health workout routes and GPX files ([import-and-export.md](import-and-export.md)). Trackex only reads from Health.

**Can I export my data?**
A day at a time as GPX 1.1 in the app. On the hub's computer, `trackex-hub export` writes a month, a year or everything as one GPX file ([cli.md](../hub/cli.md#export)). The hub's database is yours too: `trackex-hub backup` writes a standard SQLite file.

**How do I delete a day, or everything?**
See [delete a day](import-and-export.md#delete-a-day), [reset the iPhone and Watch apps](import-and-export.md#reset-trackex) and [delete everything](import-and-export.md#delete-everything).

**Does the sample data record or upload anything?**
No ([sample-data.md](sample-data.md)).

## Help

**Something is not working.**
[troubleshooting.md](troubleshooting.md).

**Where do I report a bug?**
See [SUPPORT.md](../../SUPPORT.md) for where to ask and what to include. Do not attach coordinates, history, backups or pairing codes.
