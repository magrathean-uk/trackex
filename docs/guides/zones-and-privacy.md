# Zones and privacy

A zone is a circle on the map that Trackex never records: your home, your work, a friend's house. This page also lists what the app asks for and what leaves your phone.

## What a zone does

- Points inside a zone are dropped on the iPhone before anything is uploaded. The hub never receives them.
- A position is also dropped when its accuracy leaves open whether it is inside: a fix 1 m outside the edge with an accuracy of 5 m could be inside, so it is not kept. The route has a break there. Expect some points just outside a zone to be missing.
- GPX, Timeline and Overland positions that carry no accuracy are judged by where they are. A position from the iPhone, the Watch or Health whose accuracy is unknown is dropped whenever you have a zone.
- The Apple Watch sleeps inside a zone and records nothing there ([apple-watch.md](apple-watch.md)).
- Zones apply to imports too: points inside a zone are left out of a Health or GPX import, and the preview says how many ([import-and-export.md](import-and-export.md)).
- The Map and Days draw your history with your zones cut out.
- Zones are not uploaded as zones. The hub does not know where they are.
- So that your zones survive deleting and reinstalling the app, Trackex keeps a copy of each zone in your Keychain: its name, centre and radius, with the time of its last change, and a marker without name or place for a zone you deleted. If you use iCloud Keychain, Apple syncs it, encrypted end to end. Nothing else about your zones is stored there.

## Add a zone

1. Open **Settings > Zones**. The map shows a cross at its centre.
2. Move the map until the cross is over the place. The map opens at your last known position, or your last recorded point, or your region. Until you have moved it, a note above **Add Zone Here** says **Move the map to the place first**, and the button waits.
3. Choose **Add Zone Here**. A circle appears, named **Zone 1**, **Zone 2** and so on, with a radius of 150 m.
4. Change the **Name** if you like. Drag the **Radius** slider: 25 m up to 5 km, in steps of 5 m. In a region that uses miles the radius is shown in yards or feet, and in miles. A zone made in an earlier version keeps its own radius. Make the circle a little bigger than the place, so the edge of your garden is not recorded either.
5. Choose **Save**. Choose **Cancel** to throw the zone away. **Delete Zone** appears apart, below them, for a zone you have already saved.

You can have up to 100 zones; Trackex says so when you try to add another. A zone cannot be centred beyond 84 degrees of latitude, near where the map ends.

### Points you have already recorded

After you save a new zone, or make a saved one larger, Trackex asks **Delete or keep the points inside this zone?** It says how it works: the points are deleted from the phone and from your hub, and this cannot be undone.

- **Delete Points** deletes them. The panel then shows how many were removed on the phone and, once the hub confirms, on the hub. If the hub does not accept the request it says so, and the points on the hub stay.
- **Keep Points** leaves them stored but hidden, on the hub too if they were already sent. They stay hidden while the zone exists, and show again if you delete the zone.

If the app closes before you answer, Trackex asks again the next time you open **Settings > Zones**.

## Change or delete a zone

1. Open **Settings > Zones**. The list says **No zones**, **1 zone** or **N zones**.
2. Tap a zone to change its name or radius, then **Save**.
3. To delete: tap the zone and choose **Delete Zone**, or swipe it and choose **Delete**. Confirm **Delete Zone**. Points you chose to keep inside it will show on the map again. The zone is removed from the Keychain copy as well.

## After a reinstall

When Trackex is installed again, it waits for your zones from iCloud Keychain before it records anything at all, inside or outside them. Settings shows **Recording on hold** and a **Restoring zones** card, with a badge on the tab, and the map says **Recording is on hold until your zones are set up.** If they do not arrive, the card offers **Add Zones**, **Done Adding Zones** (once you have added one) and **Start Without Zones**. If there is no zone in your iCloud Keychain, the card is called **Places to leave out** and offers the same choices. Recording starts when the zones are back or you choose one of the last two; the time before that is not recorded. If your zone backup is kept but cannot be read, the app says to check that iCloud Keychain is syncing, then reopen Trackex.

To erase all zones and their iCloud Keychain copy along with other app data, use [Reset Trackex](import-and-export.md#reset-trackex).

### If the backup holds too many zones

Trackex restores the backup only if this iPhone and the backup together have 100 zones or fewer. Otherwise it restores nothing from the backup, leaves the backup as it is and keeps the zones already on the iPhone. Changes you make to zones meanwhile stay on the iPhone and are not backed up.

**Zones**, **Import** and, during first run, **Places to leave out** say so and, when deleting here is enough, how many zones to delete. Delete them in **Settings > Zones**. The restore happens as soon as the two lists fit, and the deleted zones are removed from the backup too.

- On a new installation, recording still waits. **Start Without Zones** or **Done Adding Zones** starts it with only the zones on the iPhone.
- On an iPhone that was already recording, it goes on with only the zones on that iPhone. Zones that are only in the backup are not left out, of recording or of imports, until the restore succeeds.
- If the backup alone has more than 100 zones that are not on this iPhone, deleting here is not enough. If another iPhone still has those zones, delete some there until 100 or fewer remain. Trackex tries again when you return to it and every few minutes.

## Permissions

| Permission | Why | When it is asked | If you refuse |
| --- | --- | --- | --- |
| Location: While Using, then Always, with Precise Location | Recording where you go, in the background and with the phone locked. This is the app's purpose | First run, **Location access** | Settings shows **Stopped**, with the cause. **Fix** opens the iPhone's settings for Trackex |
| Camera | Scanning the pairing QR code. No image is kept | When you choose **Scan QR Code** | **Paste Invitation**, or **Choose Photo** of the code |
| Local network | Reaching your hub on your home network | When you first pair | The phone cannot reach a hub on your LAN. Turn it on in iPhone Settings > Privacy & Security > Local Network > Trackex |
| Health (optional) | Reading the routes of your workouts. It never writes to Health | When you choose **Allow Health and Import** | Nothing is imported from Health |
| Notifications (optional) | A local reminder if recording stops. No notification service is used | First run, **Alert when tracking stops** | You get no alert. Settings shows **Stop alerts** with the way to turn it on |
| Files you choose | Reading GPX files | When you choose **Choose GPX Files** | Nothing is imported |

On the Apple Watch: location while the Watch records, motion to tell when you are moving, and notifications for the re-arm reminder.

You can withdraw any permission in the iPhone's Settings at any time.

## What leaves the phone

Your history goes only to the hub you paired with, over HTTPS, pinned to the hub's own certificate:

- Each recorded point: time, time zone offset, coordinates, altitude, accuracy, speed, direction, whether it came from the phone, the Watch or an import, and a few flags the hub uses to draw routes. Also a random identifier for this installation.
- The date, or the circle, of a day or an area you delete, so the hub can delete the points.
- Your iPhone's name, so you can recognise it in `trackex-hub devices`.

Also sent, to Magrathean's own servers and never to anyone else: anonymous crash reports and one batch of usage counts a day (the app and iOS version, device class, language and region, whether a Watch and a hub are paired, a rough range for days of history, and whether GPX import has been used). A crash report has the stack trace, the app and iOS version, the device model, how much memory the iPhone has, how much of it was free and how much the app used, and whether the app was in the foreground. Once per installation the app also sends that it was opened for the first time. They are always on, have no setting in the app, carry no identifier, location, zone or route, and are not linked to you. Not collected: accounts, advertising, tracking. The developer sees none of your locations or history. The full text is the [privacy notice](../../PRIVACY.md).

The background map comes from Apple Maps. To draw it, your iPhone asks Apple for the area on screen, which can be a place you have been or the place of a zone. Trackex does not send Apple your recorded points or your zones. If the app has no location and no history yet, it asks Apple's map search for your country or region by name. Sample data asks Apple Maps for its fictional routes.

Backups of your iPhone, in iCloud or on a computer, include the points and zones stored on the phone. An iCloud backup is end-to-end encrypted only with Advanced Data Protection. What a backup holds and how to leave Trackex out: [data and retention](../architecture/data-and-retention.md#in-backups-of-your-iphone).

The key that lets the app talk to your hub is kept in the Keychain on this iPhone only and is never synced.

Diagnostic logs stay on your devices. Test installs can view and share them; the App Store version hides them, and nothing is uploaded automatically.

## If it does not work

See [troubleshooting.md](troubleshooting.md#recording-and-permissions).
