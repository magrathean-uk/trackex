# Trackex privacy notice

Trackex is published by Magrathean UK Ltd. This notice covers the Trackex iPhone app, its Apple Watch app and the Trackex hub. It is the source of the page published at <https://magrathean.uk/solutions/trackex/app/privacy/>.

## In short

Magrathean UK Ltd collects no location or history from Trackex. The app has no accounts, no advertising and no tracking. The iPhone app sends crash reports and anonymous usage counts, with no identifier, to Magrathean's own servers. They are always on, they are not linked to you, and nothing goes to any other company. Trackex uploads your history to the hub you run and pair with the app. We cannot see it.

## What the app reads

- **Location**, while the app is in use and in the background, to record where you go and how fast. Background location is the app's purpose; you can withdraw the permission in iOS Settings at any time.
- **Health workout routes**, only if you allow it, to add the routes of your workouts to your history. Trackex reads workouts and their routes and never writes to Health.
- **Files you choose** to import (GPX). Nothing else on the device is read.
- **The camera**, only while you scan the pairing QR code shown by your hub. No image is kept.
- **On the Apple Watch**, location. While tracking is armed, the watch keeps a low-accuracy background location session open so that it can notice when the phone has been left behind and record in its place; watchOS shows the Trackex icon at the top of the watch face while that session runs, and Stop on the watch ends it. The watch passes the points it records to your iPhone, which sends them on.
- **On the Apple Watch**, motion data, read on the watch to tell whether you are moving. It stays on the watch and is not stored or uploaded.

## Where it goes

- **On your iPhone and Apple Watch.** Points are stored on the device, protected by iOS data protection, and kept in an outbox until your hub confirms it has them.
- **Hub uploads.** The app sends each point (time, time zone offset, coordinates, altitude, accuracy, speed, direction, whether it came from the phone, the watch or an import, and a few flags the hub uses to draw routes) together with a random identifier for this app installation. When you delete a day or an area, the app sends the hub that date or that circle so it can delete the points. The connection is HTTPS, pinned to your hub's own certificate when you pair. The app reads your history back from the same hub to draw the map and days.
- **Zones stay on your devices.** Places you mark as zones never leave your iPhone and Apple Watch as zones; points inside them are removed on the device before anything is uploaded. So that your zones survive deleting and reinstalling the app, the app keeps a copy of the zone circles (centre and radius) in your Keychain, which Apple synchronises through iCloud Keychain when you have it turned on. Apple encrypts iCloud Keychain end to end.
- **Pairing.** Your iPhone sends its device name to the hub so you can identify it there. The token that lets the app talk to your hub is stored in the Keychain on this iPhone only and is never synchronised.
- **GPX export.** When you export a day, the file contains route points. You choose where to save or share it.
- **Notifications** are local reminders made on the device. No notification service is used.
- **Diagnostics.** The app keeps diagnostic logs on your devices, including location details for fixes kept by the Watch. Test installs let you view and share these logs. The app does not upload them automatically.
- **Crash reports.** When the iPhone app crashes, hangs or is stopped for using too much memory, it sends a report to Magrathean's own crash server (the open-source sentry-cocoa SDK sending to a self-hosted GlitchTip): the stack trace, app and iOS version and device model. Reports hold no location, zone, history, name, account, user or install ID, device hash or IP address. There is no setting for this in the app; Magrathean can stop all uploads remotely. Reports are kept for 90 days.
- **Usage counts.** Once a day, after the day ends, the iPhone app sends anonymous counts to Magrathean's own statistics server (Umami): that it was opened that day (with the app and iOS version, device class, and the language and region set on the phone), whether a watch is paired, whether a hub is paired, roughly how many days of history the phone holds (a range such as 8-30) and whether GPX import has been used. There is no identifier of any kind and no location, zone, route or hub address. There is no setting for this in the app; Magrathean can stop all uploads remotely.

## Reset Trackex

Choose **Reset Trackex** in the iPhone app's Settings to erase its local history, unsent uploads, caches, imports, diagnostics, settings, hub pairing and the iCloud Keychain copy of your zones. Other devices running Trackex can write their zones back to iCloud Keychain. The iPhone returns to Welcome and holds recording until setup is complete. It also stops tracking and erases its data on your Apple Watch. If the Watch cannot complete the erase, Trackex keeps the request and retries when it connects. Hub history, your original Health data and files you saved elsewhere stay where they are. The iPhone keeps a short reset log of step names, outcomes and error codes, with no personal data, until the next reset.

## Your hub

The hub runs on a computer you control. It keeps your points in a SQLite database on that computer and does not send them anywhere. You decide where it runs, who can reach it, how it is backed up and when the data is deleted. Deleting a day or an area in the app deletes it on the hub. Uninstalling the hub and deleting its data directory removes everything it held.

## App Store privacy label

Data Not Linked to You. Magrathean UK Ltd collects crash reports and anonymous usage counts from the iPhone app (Diagnostics and Usage Data, used for app functionality and analytics). They are not linked to the user, and there is no tracking. Location and Health data go only to a hub the user operates, so Magrathean collects none of it.

## Children

Trackex is not directed at children.

## Changes and contact

We will update this notice if the app's behaviour changes, and the date below will change with it. Questions: <contact+trackex@magrathean.uk>. The [Magrathean privacy policy](https://magrathean.uk/privacy/) covers everything else, including your rights and how to contact us.

Last updated: 10 December 2026.
