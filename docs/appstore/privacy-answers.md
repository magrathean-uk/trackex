# App Privacy answers

Answer in App Store Connect, App Privacy: **Data Linked to You: none. Data Not Linked to You: Crash Data, Performance Data, Other Diagnostic Data and Product Interaction.** Not used for tracking.

Question: "Do you or your third-party partners collect data from this app?" Answer: **Yes, we collect data that is not linked to the user.**

## Why this is correct

Apple defines collecting as transmitting data off the device in a way that lets the developer or its third-party partners access it for longer than needed to service the request in real time. The iPhone app sends two kinds of anonymous data to Magrathean UK Ltd's own servers, always on, with no identifier and no link to the user. Neither goes to any other company, and nothing is used for tracking.

| Data | Where it goes | Collected by the developer |
|---|---|---|
| Crash reports (stack trace, app and iOS version, device model, how much memory the iPhone has, how much of it was free and how much the app used, and whether the app was in the foreground; no location, zone, history, name, user or install ID, device hash or IP address) | Magrathean's own crash server (sentry-cocoa to a self-hosted GlitchTip), kept 90 days | Yes, not linked to the user. Crash Data, Performance Data, Other Diagnostic Data, for app functionality |
| Usage counts, one batch a day (opened that day, app and iOS version, device class, language and region, whether a Watch and a hub are paired, a range for days of history, whether GPX import has been used), and once per installation that the app was opened for the first time, with the app version | Magrathean's own statistics server (self-hosted Umami), kept 90 days, then reduced to monthly totals | Yes, not linked to the user. Product Interaction, for analytics |
| Location points (time, coordinates, altitude, accuracy, speed, direction, source) | Only the hub the user installs and runs on their own computer, over HTTPS pinned at pairing | No: the developer has no access to the user's hub |
| Health workout routes (read only, on request) | Stored as points on the device, then the user's own hub | No |
| Zones (name, centre and radius, with the time of the last change) | The user's Keychain, synchronised by Apple through iCloud Keychain when the user has it on; end-to-end encrypted by Apple. Also in the user's own iPhone backups, with the points. | No: an Apple service, not readable by the developer |
| Map area on screen, the country or region name for map search, and the fictional sample routes | Apple Maps, through MapKit | No: an Apple service, not readable by the developer |
| Pairing token | Keychain on this iPhone only, never synchronised | No |
| Random installation identifier | Sent with each batch to the user's own hub only | No |
| Camera frames | Used live to read the pairing QR code; no image is kept | No |
| Diagnostic logs | Kept on your devices. The Watch log can include location details. Test installs let the owner share logs. | No. Sharing is optional and initiated by the owner. |

There are no accounts, advertising or tracking SDKs. There is no in-app switch for the crash reports and usage counts; only Magrathean's server switch can stop them. The packages that make network requests are sentry-cocoa and the vendored Magrathean telemetry and stats packages, all sending to Magrathean's own servers. The other two linked packages (GRDB, CoreGPX) make none.

## Where the same statement is made

These must stay in agreement; a change to any one changes all of them.

- `PRIVACY.md`, "App Store privacy label" (published at the Privacy Policy URL).
- The privacy manifests, `App/iOS/PrivacyInfo.xcprivacy`, `App/Watch/PrivacyInfo.xcprivacy` and `App/WatchWidget/PrivacyInfo.xcprivacy`: `NSPrivacyTracking` false and no tracking domains. The iPhone manifest declares Product Interaction (Analytics), Crash Data, Performance Data and Other Diagnostic Data (App Functionality), each not linked to the user and not used for tracking; the Watch app and widget send nothing and keep an empty `NSPrivacyCollectedDataTypes`. `scripts/check-appstore-readiness.sh` checks both.
- The onboarding copy: it must not say Trackex collects no analytics or sends no data (it does not today).

## Tracking

Tracking (App Tracking Transparency): **No**. The app does not link data with third-party data for advertising or share it with data brokers. No `NSUserTrackingUsageDescription`.

## Required-reason APIs declared in the manifests

| Target | Category | Reason | Where |
|---|---|---|---|
| iPhone app | User defaults | CA92.1 (the app's own settings) | app and package code using `UserDefaults.standard` |
| iPhone app | System boot time | 35F9.1 (time between in-app events) | `Sources/TrackexTracking/Engine/LaunchReason.swift`: relaunch after a restart |
| Watch app | User defaults | CA92.1, 1C8F.1 (App Group shared with the widget) | `App/Watch/UI/WatchStatusModel.swift`, `App/Watch/Arming/BootMirror.swift` |
| Watch app | System boot time | 35F9.1 | `App/Watch/System/BootTime.swift`, `App/WatchWidget/ComplicationRestart.swift` |
| Watch widget | User defaults | 1C8F.1 (App Group shared with the watch app) | `App/WatchWidget/ComplicationViews.swift` |
| Watch widget | System boot time | 35F9.1 | `App/WatchWidget/ComplicationRestart.swift` |

`scripts/check-appstore-readiness.sh` derives these from the code and fails when a manifest over- or under-declares.
