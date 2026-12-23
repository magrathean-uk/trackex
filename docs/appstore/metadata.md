# App Store metadata

Locale: English (U.K.), the primary language. Each `##` section is one App Store Connect field; the text in its fenced block is the exact value. `scripts/check-appstore-readiness.sh` checks the lengths and URLs. Set in App Store Connect on 10 December 2026, except the promotional text and What's New below, which are still to be set. The promotional text can change at any time. What's New and the description change only with a new version, so set the description again with it.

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

## What's New

```text
From version 2027.1.0 the iPhone app sends anonymous crash reports and daily usage counts to Magrathean's own servers. They never include your location, routes or zones, and there is no setting for them. The notes for 2027.1.0 should have said so.
```

<!-- For the first version after 2027.1.0 (8). -->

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
No accounts or advertising. Location and Health data go only to the hub you run. Anonymous crash reports and usage counts go to Magrathean, never your location or routes.

Continued use of GPS running in the background can decrease battery life.
```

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
| Availability | iPhone only; the Watch app ships inside the iPhone app; not on Mac or Vision Pro |
| Licence agreement | Apple's standard EULA |
| Content rights | No third-party content |
| Export compliance | `ITSAppUsesNonExemptEncryption` false in the Info.plist (HTTPS only) |
| Version | 1.0 in App Store Connect; the build's `MARKETING_VERSION` (`Config/Version.xcconfig`) must match it at upload |
