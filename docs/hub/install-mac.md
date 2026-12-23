# Install the hub on a Mac

Trackex Hub is a menu-bar app. It runs the hub as a background service for your user, so the hub keeps running when the app is closed and starts again when you log in.

You need macOS 13 or later on Apple silicon or Intel, and a Mac that stays on while you want your phone to upload.

## Install

1. Download `Trackex-Hub-<version>.dmg`, `SHA256SUMS` and `SHA256SUMS.asc`. Check who made the release first: verify the signature `SHA256SUMS.asc` as in [Verifying a release](../releases/verification.md#verifying-a-release). Then check the DMG: `shasum -a 256 -c SHA256SUMS --ignore-missing` must print `OK`.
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

- The status line says whether the hub itself answers. If another program holds its port, or the hub stopped with an error, the line says that and the last line of the hub's log stands below it. The next lines show the hub's address and how many phones are paired.
- **Pair a Phone** shows a new one-time QR code. **New Code** and closing the window cancel the code before it, and any other invitation that has not been used. If the hub cannot cancel it, the code still ends by itself after 15 minutes.
- **Stop Hub** and **Start Hub**. A stopped hub stays stopped at login until you start it again.
- **Keep Mac Awake While Hub Runs** stops idle sleep while the hub runs, so uploads are not missed. A closed MacBook lid still sleeps.
- **Show Hub Data** opens the data folder.
- **Remove Hub Service** and **Delete Hub and Data**: see [maintenance.md](maintenance.md).
- **Quit** closes the menu-bar app only; the hub keeps running. While the app starts, stops or restarts the hub, the menu says so and Quit waits until it is done.

## Using the hub from Terminal

The hub's own command is inside the app and uses the same config by default:

```sh
"/Applications/Trackex Hub.app/Contents/MacOS/trackex-hub" status
"/Applications/Trackex Hub.app/Contents/MacOS/trackex-hub" invite --qr
"/Applications/Trackex Hub.app/Contents/MacOS/trackex-hub" devices
```

If the hub was installed with `pipx` and `trackex-hub setup`, the app leaves that service alone and its menu says **Managed by trackex-hub setup**; see [pipx and the app together](install-pipx.md#macos-pipx-and-the-trackex-hub-app-together).

## If something is wrong

More in [troubleshooting.md](../guides/troubleshooting.md#the-hub-will-not-start).

- **The phone cannot connect**: check that it is on the same Wi-Fi, that you chose Allow in step 4 (System Settings > Network > Firewall > Options lists `trackex-hub`), and that the status line says **Hub answering**.
- **Another program uses the hub's port**, or the log says that port 8443 is in use: quit that program. macOS tries to start the hub again about every 30 seconds, so there is nothing to choose in the menu. To use another port instead, see [configuration.md](configuration.md#where-the-file-is).
- **Uploads stop overnight**: turn on **Keep Mac Awake While Hub Runs**, or set the Mac not to sleep in System Settings > Energy.
