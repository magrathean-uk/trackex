# App Store metadata

Locale: English (U.K.), the primary language. Each `##` section is one App Store Connect field; the text in its fenced block is the exact value. `scripts/check-appstore-readiness.sh` checks the lengths and URLs. Subtitle and promotional text are drafts until the design track signs them off with the screenshots.

## Name

```text
Trackex
```

<!-- 30 characters. Not yet reserved: no app record exists for com.magrathean.trackex. If "Trackex" is taken when the record is created, use "Trackex: Location History". -->

## Subtitle

```text
Self-hosted location history
```

## Promotional text

```text
Your location history on one map, coloured by speed, stored on a hub you run.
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
No accounts, analytics or advertising. Location and Health data go only to the hub you run.

Continued use of GPS running in the background can decrease battery life.
```

## Keywords

```text
location history,GPS,map,travel,route,speed,self-hosted,diary,journey,places,tracker,trip,logger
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
2026 Magrathean UK Ltd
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
| SKU | trackex |
| Price | Free, with no in-app purchases |
| Availability | iPhone only; the Watch app ships inside the iPhone app; not on Mac or Vision Pro |
| Licence agreement | Apple's standard EULA |
| Content rights | No third-party content |
| Export compliance | `ITSAppUsesNonExemptEncryption` false in the Info.plist (HTTPS only) |
| Version | 1.0.2 (`Config/Version.xcconfig`) |
