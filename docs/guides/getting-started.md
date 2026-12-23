# Getting started

This guide takes you from nothing to a recorded day: install the hub on a computer at home, install Trackex on your iPhone, pair the two, allow the permissions and check that points arrive.

You need:

- An iPhone running iOS 26.4 or later. The Apple Watch app, if you want it, needs watchOS 26.4 or later.
- A computer that stays on at home, on the same Wi-Fi as the phone: a Mac, a Linux machine, or a Windows PC with WSL2. This is where your history is kept ([hub overview](../hub/README.md)).

Want to look around first? Open Trackex on a fresh phone and choose **Try with Sample Data**. See [sample-data.md](sample-data.md). You can do the steps below afterwards.

## 1. Install the hub

Pick one install and follow its page. The pipx install is the shortest on a computer you are comfortable using a terminal on.

| You have | Guide |
| --- | --- |
| A Mac, Linux machine or Windows PC with WSL2 | [install-pipx.md](../hub/install-pipx.md) |
| A Mac, and no wish to use Terminal | [install-mac.md](../hub/install-mac.md) |
| A Debian or Ubuntu machine, or a Raspberry Pi | [install-debian.md](../hub/install-debian.md) |
| A machine that already runs Docker | [install-docker.md](../hub/install-docker.md) |

With pipx the whole install is two commands:

```sh
pipx install trackex-hub
trackex-hub setup
```

`setup` ends by printing a QR code. Leave it on the screen.

## 2. Install Trackex and walk through the first pages

Install Trackex from the App Store and open it. The first run has a short series of pages. Pages 2 to 7 have a **Back** button.

1. **Welcome to Trackex.** Choose **Get Started**.
2. **Privacy.** Choose **Continue**.
3. **Location access.** Choose **Continue**, then answer the iPhone's own Location prompt. iPhone asks in two steps: choose While Using first, then Always. Keep Precise Location on. Trackex needs Always to record with the phone locked ([zones-and-privacy.md](zones-and-privacy.md#permissions)). If you answer less than that, the page says what is missing and offers **Open Settings** or **Continue Anyway**.
4. **Set up hub.** You have done this in step 1. Choose **My Invitation Is Ready**. If the hub is not installed yet, **Send Setup Link** sends the setup guide to your computer, and **Set Up Later** skips ahead to the places to leave out in step 8, because nothing is recorded until you answer that. Then the Map shows a **Pair** card until you pair.
5. **Connect to your hub.** Choose **Scan QR Code** and scan the code on the computer. If the camera cannot be used, **Paste Invitation**, **Paste from Clipboard** and **Choose Photo** (a screenshot of the code) do the same job. iPhone asks to allow the camera, and then to allow Trackex to find devices on your local network. Choose **Allow** both times.
6. **Confirm your hub.** Trackex shows the host and the first half of the certificate fingerprint. Compare them with your hub (`trackex-hub status` prints `hub_url` and `tls_pin`), then choose **Pair with This Hub**.
7. **Connection test.** Trackex reads from the hub. When it passes, choose **Continue**. If the hub is asleep or out of reach, **Continue Anyway** goes on: the pairing is saved.
8. **Places to leave out, and Health.** Trackex asks every new install about places to leave out: **Choose Places** or **Start Without Zones** ([zones-and-privacy.md](zones-and-privacy.md)). Nothing is recorded until you answer, unless your zones from an earlier install arrive from iCloud Keychain first. Then **Import from Health** offers to add past workout routes: **Allow Health and Import**, or **Skip for Now**. You can do it later from Settings ([import-and-export.md](import-and-export.md)).
9. **Preparing your map.** Trackex reads your history. **Continue in the Background** moves on without waiting.
10. **Alert when tracking stops.** Asked only if you have not answered before. **Continue** leads to the iPhone's own notification prompt, which lets Trackex tell you if recording stops. **Not Now** skips it.

The app now shows the Map tab. Nothing is drawn yet: it says **No recorded days yet.**

If a step fails, see [troubleshooting.md](troubleshooting.md).

## 3. Record a day

1. Leave Trackex alone. It records in the background, with the phone locked.
2. Take a short walk.
3. Open **Settings**. The card at the top says **Recording**.

## 4. Check that points arrived

1. In **Settings**, the **Upload details** row says **12 waiting** while points are still on the phone and **Up to date** when nothing is; open it for **Last upload**, when the hub last took some. Points stay on the phone until the hub confirms them. Uploads happen in the background, so allow a little time.
2. On the computer, `trackex-hub status` prints one line of JSON. `"devices_active":1` shows that one phone is paired. The number includes pairings that have expired; `trackex-hub devices` shows the state of each.
3. Open the **Days** tab. Today appears with its distance, duration and top speed. Tap it to see the route ([iphone-app.md](iphone-app.md#days)).
4. Open the **Map** tab. Your route is drawn, coloured by speed.

## Next

- [Use the iPhone app](iphone-app.md).
- [Add the Apple Watch](apple-watch.md).
- [Mark home and work as zones](zones-and-privacy.md), so they are never recorded.
- [Reach the hub away from home](../hub/away-from-home.md).
- [Back up the hub](../hub/maintenance.md#back-up).

## If it does not work

See [troubleshooting.md](troubleshooting.md).
