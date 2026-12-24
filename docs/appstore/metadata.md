# App Store metadata

Locale: English (U.K.), the primary language. Each `##` section is one App Store Connect field; the text in its fenced block is the value to enter. `scripts/check-appstore-readiness.sh` checks the lengths and URLs.

**This is not the live listing.** The text below was entered on 10 December 2026 for version 1.0. The name, subtitle, promotional text and description were changed in App Store Connect afterwards, and the changes were not copied back. Do not enter these blocks for a new version: first copy the live text of every field from App Store Connect into this file, then complete What's New below with the version it is for. Three texts are newer than the live listing and stay as they are here: the promotional text, which can be entered at once, and What's New and the last bullet of the description, which go in with the next version. In the live description that bullet replaces the last one under ZONES AND PRIVACY. Until that version is `MARKETING_VERSION`, the readiness check names the gap, and refuses a candidate for submission.

## Name

```text
Trackex
```

<!-- Reserved: app record 6842465010. -->

## Subtitle

```text
Self-hosted location history
```

## Promotional text

```text
See every route on one map and keep your history on a hub you own. The app sends Magrathean only anonymous crash reports and usage counts, never your location.
```

## Description

```text
An all-time map of where you have been, coloured by speed. Recording runs in the background, also with your iPhone locked.

YOUR OWN HUB
No account and no cloud of ours. Your iPhone sends route history to the Trackex hub, a small server you install on your own computer and pair by QR code.

DAYS
Each day's route, distance and speed. Deleting a day or an area also deletes it on your hub.

APPLE WATCH
Records when you leave your iPhone behind, then hands its points to your iPhone.

APPLE HEALTH
Imports the routes of past workouts. Trackex only reads workout routes and never writes to Health.

GPX IMPORT
Routes from other apps and devices, as GPX files.

ZONES
Places such as home and work. Points inside them are removed on your devices before anything is uploaded.

SAMPLE DATA
"Try with Sample Data" on the first screen shows a fictional history without a hub.

PRIVACY
• No account and no advertising. Location and Health data go only to the hub you run. Anonymous crash reports and usage counts go to Magrathean, never your location or routes.

Continued use of GPS running in the background can decrease battery life.
```

## What's New

Version: none recorded

```text
From version 2027.1.0 the iPhone app sends anonymous crash reports and daily usage counts to Magrathean's own servers. They never include your location, routes or zones, and there is no setting for them. The notes for 2027.1.0 should have said so.
```

<!-- This text is for the next version, whatever its number. For the release, replace the line above it with "Version: x.y.z". Do it last, after every other field was compared with App Store Connect. -->

## Keywords

```text
GPS,map,travel,route,speed,diary,journey,places,tracker,trip,visited,commute,walking,cycling,driving
```

## Support URL

```text
https://magrathean.uk/solutions/trackex/app/support/
```

## Privacy Policy URL

```text
https://magrathean.uk/solutions/trackex/app/privacy/
```

## Marketing URL

```text
https://magrathean.uk/solutions/trackex/
```

## Copyright

```text
© 2026 Magrathean UK
```

## Primary category

```text
Navigation
```

## Secondary category

```text
Travel
```

## Age rating

```text
4+
```

Answers to the age rating questionnaire (the 2025 form with 4+, 9+, 13+, 16+ and 18+):

| Question | Answer |
|---|---|
| Parental controls; age assurance | No; No |
| Unrestricted web access | No |
| User-generated content | No |
| Messaging and chat | No |
| Advertising | No |
| Cartoon or fantasy violence; realistic violence; prolonged graphic or sadistic violence; guns or other weapons | None |
| Profanity or crude humour; mature or suggestive themes; horror or fear themes | None |
| Sexual content or nudity; graphic sexual content and nudity | None |
| Alcohol, tobacco or drug use or references | None |
| Medical or treatment information | None |
| Health or wellness topics | No (Health is used only to import workout routes as map data) |
| Simulated gambling; gambling; contests | None; No; No |
| Loot boxes | No |
| Made for Kids | No |

Result: 4+.

## Other App Store Connect fields

| Field | Value |
|---|---|
| Bundle id | com.magrathean.trackex (registered; the Watch app and widget ids are registered too) |
| SKU | TRACKEX |
| Price | Free, with no in-app purchases |
| Availability | Meant to be iPhone only, with the Watch app inside the iPhone app. The store page also offered it on Macs with Apple silicon and on Apple Vision Pro in December 2026. That is set in App Store Connect under Pricing and Availability, not in the build: turn off **Make this app available** for both |
| Licence agreement | Recorded as Apple's standard EULA on 10 December 2026; the live description links to a Terms of Use page, so check this field in App Store Connect |
| Content rights | No third-party content |
| Export compliance | `ITSAppUsesNonExemptEncryption` false in the Info.plist (HTTPS only) |
| Version | The build's `MARKETING_VERSION` (`Config/Version.xcconfig`); the version in App Store Connect must match it at upload |
