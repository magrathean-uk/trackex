# App Review notes

Paste the section below into App Store Connect, App Review Information, Notes. Sign-in required: **No** (Trackex has no accounts). Contact details are entered in App Store Connect, not kept here.

## Notes for the reviewer

```text
Trackex records the owner's location history and shows it as an all-time map. History is stored on a small server the user installs and runs themselves (the Trackex hub); the app has no accounts and sends nothing to us. You do not need a hub to review the app.

To review without a hub (recommended):
1. Install and open the app on a fresh device. The first page is "Welcome to Trackex".
2. Tap "Try with sample data".
3. The app opens on the Map tab with a "Sample data" label: two weeks of fictional walks, a run, bike rides and drives along real streets in San Jose; no real person's data. With a network connection the trips are routed by Apple Maps; offline they use built-in routes. Open the Days tab and any day to see its route, distance and speed.
4. While sample data is on, nothing is recorded or uploaded and Health and GPX imports are off. To leave it, open Settings and tap "Connect your own hub", which returns to the hub setup step.

The sample is offered only on a fresh install that has never been paired or recorded anything.

To see the real setup and its permission requests, tap "Get started" instead of "Try with sample data":
- Location (While Using, then Always, with Precise Location): recording where the user goes, in the background and with the phone locked, is the app's core purpose. The request is explained on its own page before iOS asks.
- Camera: used only to scan the QR code the user's hub shows when pairing. No image is kept.
- Local network: the app talks to the user's own hub, which is often on the home network.
- Health (optional, offered after pairing): the app reads workout routes to add past workouts to the map. It never writes to Health.
Completing setup needs a running hub; the steps stop at the hub setup page without one.

Apple Watch: the watch app records when the iPhone is left behind and passes its points to the iPhone. It needs the paired iPhone app.

Encryption: the app uses only HTTPS through Apple's networking (ITSAppUsesNonExemptEncryption is false).
Privacy: no data is collected by the developer; location and Health data go only to the user's own hub. Privacy policy: https://magrathean.uk/solutions/trackex/app/privacy/
```

## Guidelines this answers

| Guideline | Point | Where in the notes |
|---|---|---|
| 2.1 App completeness | Fully reviewable without a server | Sample data path |
| 2.5.4 Background modes | Background location is the core purpose | Location bullet |
| 4.2 Minimum functionality | The map, days and speed history are visible in sample data | Step 3 |
| 5.1.1 Data collection and storage | No accounts, purpose of each permission | Permission bullets |
| 5.1.3 Health | Read only, workout routes, not shared with anyone but the user's hub | Health bullet, privacy policy |

## Before submitting

- The Privacy Policy and Support pages (docs/legal/app-store-urls.md) are live.
- The submitted build is a Release build in which Diagnostics is hidden (App Store receipt check).
- Re-read step 3 against the build: wording of the "Sample data" label and the "Connect your own hub" row comes from `App/iOS/Shell/DemoMode.swift` (`DemoText`) and `App/iOS/Shell/OnboardingCopy.swift`.
