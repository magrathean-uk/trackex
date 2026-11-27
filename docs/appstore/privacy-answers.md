# App Privacy answers

Answer in App Store Connect, App Privacy: **Data Not Collected**.

Question: "Do you or your third-party partners collect data from this app?" Answer: **No, we do not collect data from this app.**

## Why this is correct

Apple defines collecting as transmitting data off the device in a way that lets the developer or its third-party partners access it for longer than needed to service the request in real time. Trackex sends nothing to Magrathean UK Ltd or to anyone acting for it:

| Data | Where it goes | Collected by the developer |
|---|---|---|
| Location points (time, coordinates, altitude, accuracy, speed, direction, source) | Only the hub the user installs and runs on their own computer, over HTTPS pinned at pairing | No: the developer has no access to the user's hub |
| Health workout routes (read only, on request) | Stored as points on the device, then the user's own hub | No |
| Zone circles (centre and radius) | The user's Keychain, synchronised by Apple through iCloud Keychain when the user has it on; end-to-end encrypted by Apple | No: an Apple service, not readable by the developer |
| Pairing token | Keychain on this iPhone only, never synchronised | No |
| Random installation identifier | Sent with each batch to the user's own hub | No |
| Camera frames | Used live to read the pairing QR code; no image is kept | No |
| Diagnostic logs | Kept on your devices. The Watch log can include location details. Test installs let the owner share logs. | No. Sharing is optional and initiated by the owner. |

There are no accounts, analytics, advertising, crash reporting service or third-party SDKs. The two packages linked into the app (GRDB, CoreGPX) make no network requests.

## Where the same statement is made

These must stay in agreement; a change to any one changes all of them.

- `PRIVACY.md`, "App Store privacy label" (published at the Privacy Policy URL).
- The privacy manifests, `App/iOS/PrivacyInfo.xcprivacy`, `App/Watch/PrivacyInfo.xcprivacy` and `App/WatchWidget/PrivacyInfo.xcprivacy`: `NSPrivacyTracking` false, no tracking domains, an empty `NSPrivacyCollectedDataTypes`.
- The onboarding copy, page 3: "Trackex has no account to create and collects no analytics."

## Tracking

Tracking (App Tracking Transparency): **No**. The app does not link data with third-party data for advertising or share it with data brokers. No `NSUserTrackingUsageDescription`.

## Required-reason APIs declared in the manifests

| Target | Category | Reason | Where |
|---|---|---|---|
| iPhone app | User defaults | CA92.1 (the app's own settings) | app and package code using `UserDefaults.standard` |
| iPhone app | System boot time | 35F9.1 (time between in-app events) | `Sources/TrackexTracking/Engine/LaunchReason.swift`: relaunch after a restart |
| Watch app | User defaults | CA92.1, 1C8F.1 (App Group shared with the widget) | `App/Watch/UI/WatchStatusModel.swift`, `App/Watch/Arming/BootMirror.swift` |
| Watch app | System boot time | 35F9.1 | `App/Watch/Pilot/PilotLogic.swift`, `App/WatchWidget/ComplicationRestart.swift` |
| Watch widget | User defaults | 1C8F.1 (App Group shared with the watch app) | `App/WatchWidget/ComplicationViews.swift` |
| Watch widget | System boot time | 35F9.1 | `App/WatchWidget/ComplicationRestart.swift` |

`scripts/check-appstore-readiness.sh` derives these from the code and fails when a manifest over- or under-declares.
