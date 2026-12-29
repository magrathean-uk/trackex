# Install the hub on a Mac

Trackex Hub is a menu-bar app. It runs the hub as a background service for your user, so the hub keeps running when the app is closed and starts again when you log in.

You need macOS 13 or later on Apple silicon or Intel, and a Mac that stays on while you want your phone to upload.

## Install

1. The newest Mac app is 1.0.2 ([newer versions are on PyPI only](README.md#choose-an-install)). Download `Trackex-Hub-<version>.dmg`, `SHA256SUMS` and `SHA256SUMS.asc`. Check who made the release first: verify the signature `SHA256SUMS.asc` as in [Verifying a release](../releases/verification.md#verifying-a-release). Then check the DMG: `shasum -a 256 -c SHA256SUMS --ignore-missing` must print `OK`.
2. Open the DMG and drag **Trackex Hub** to **Applications**. The app will not set up from the DMG itself; open the copy in Applications.
3. Open Trackex Hub. Its icon appears in the menu bar and it offers to set up the hub. Choose **Set Up Hub**.
4. macOS asks whether `trackex-hub` may accept incoming network connections. Choose **Allow**, or your phone cannot reach it.
5. Once the hub answers, the **Pair a Phone** window opens with a QR code, the hub's address and its certificate fingerprint. Continue with [pairing.md](pairing.md), and compare the address and the fingerprint with what the phone shows. Keep the window open until the phone is paired.

## What set-up does

- Writes the hub's config, database, certificate and key to `~/Library/Application Support/Trackex Hub/` (readable only by you).
- Names the hub after your Mac's local network name, such as `Studio-Mac.local`, so it survives your router handing out a new address. To change the name, set it in System Settings > General > Sharing > Local hostname before you set up.
- Installs a LaunchAgent (`~/Library/LaunchAgents/com.magrathean.trackex.hub.plist`) that runs the hub at login and restarts it if it stops.
- Writes the hub's log to `~/Library/Logs/Trackex Hub/` (**Open Hub Log** in the menu). Each line starts with the UTC time. Above 10 MB the log starts afresh and one previous file, `hub.err.log.1`, is kept.

## The menu

- The status line says whether the hub itself answers. If another program holds its port, or the hub stopped with an error, the line says that and the last line of the hub's log stands below it. While it says **Hub updating its database**, do not stop the hub: the menu turns off Stop Hub, Keep Mac Awake, Remove Hub Service and Delete Hub and Data until the update is done. The next lines show the hub's address, how many phones are paired and when the hub was [last backed up](#back-up-every-night).
- **Pair a Phone** shows a new one-time QR code. **New Code** and closing the window cancel the code before it, and any other invitation that has not been used. If the hub cannot cancel it, the code still ends by itself after 15 minutes.
- **Stop Hub** and **Start Hub**. A stopped hub stays stopped at login until you start it again.
- **Keep Mac Awake While Hub Runs** stops idle sleep while the hub runs, so uploads are not missed. A closed MacBook lid still sleeps.
- **Show Hub Data** opens the data folder.
- **Remove Hub Service** and **Delete Hub and Data**: see [maintenance.md](maintenance.md).
- **Quit** closes the menu-bar app only and does not change the hub. The line above it says whether the hub keeps running, when the app knows. While the app starts, stops or restarts the hub, the menu says so and Quit waits until it is done.

## Using the hub from Terminal

The hub's own command is inside the app and uses the same config by default:

```sh
"/Applications/Trackex Hub.app/Contents/MacOS/trackex-hub" status
"/Applications/Trackex Hub.app/Contents/MacOS/trackex-hub" invite --qr
"/Applications/Trackex Hub.app/Contents/MacOS/trackex-hub" devices
```

If the hub was installed with `pipx` and `trackex-hub setup`, the app leaves that service alone and its menu says **Managed by trackex-hub setup**; see [pipx and the app together](install-pipx.md#macos-pipx-and-the-trackex-hub-app-together).

## Back up every night

This makes a snapshot in `~/Backups/trackex` at 03:15 every night and keeps the newest 14. Paste it into Terminal once:

```sh
mkdir -p ~/Backups/trackex ~/Library/LaunchAgents
job=~/Library/LaunchAgents/com.magrathean.trackex.hub.backup.plist
cat > "$job" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.magrathean.trackex.hub.backup</string>
  <key>ProgramArguments</key>
  <array>
    <string>/Applications/Trackex Hub.app/Contents/MacOS/trackex-hub</string>
    <string>backup</string>
    <string>--out</string><string>$HOME/Backups/trackex</string>
    <string>--keep</string><string>14</string>
  </array>
  <key>StartCalendarInterval</key>
  <dict><key>Hour</key><integer>3</integer><key>Minute</key><integer>15</integer></dict>
</dict>
</plist>
EOF
launchctl bootstrap "gui/$(id -u)" "$job"
launchctl kickstart "gui/$(id -u)/com.magrathean.trackex.hub.backup"
```

The last line makes the first backup now; a time missed while the Mac slept is made up when it wakes. `status` then shows when the last one was written as `last_backup`, and so does the app's menu. Hubs up to 1.2.0 do not know `--keep`: leave that line out there and delete old snapshots yourself. What else to keep is in [maintenance.md](maintenance.md#back-up). To end the schedule:

```sh
launchctl bootout "gui/$(id -u)/com.magrathean.trackex.hub.backup"
rm ~/Library/LaunchAgents/com.magrathean.trackex.hub.backup.plist
```

## If something is wrong

More in [troubleshooting.md](../guides/troubleshooting.md#the-hub-will-not-start).

- **The phone cannot connect**: check that it is on the same Wi-Fi, that you chose Allow in step 4 (System Settings > Network > Firewall > Options lists `trackex-hub`), and that the status line says **Hub answering**.
- **Another program uses the hub's port**, or the log says that port 8443 is in use: quit that program. macOS tries to start the hub again about every 30 seconds, so there is nothing to choose in the menu. To use another port instead, see [configuration.md](configuration.md#where-the-file-is).
- **Uploads stop overnight**: turn on **Keep Mac Awake While Hub Runs**, or set the Mac not to sleep in System Settings > Energy.
