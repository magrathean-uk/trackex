# App Store metadata

Locale: English (U.K.), the primary language. Each `##` section is one App Store Connect field; the text in its fenced block is the exact value. `scripts/check-appstore-readiness.sh` checks the lengths and URLs. Subtitle and promotional text are drafts until the design track signs them off with the screenshots.

## Name

```text
Trackex
```

<!-- 30 characters. Not yet reserved: no app record exists for com.magrathean.trackex. If "Trackex" is taken when the record is created, use "Trackex: Location History". -->

## Subtitle

```text
Every place you've ever been
```

## Promotional text

```text
Your whole location history on one map, from the streets you walk to the roads you drive, coloured by speed. Stored on a hub you run, not in our cloud.
```

## Description

```text
Trackex turns everywhere you go into one map you can keep for life.

It records your location and speed in the background, even with your iPhone locked, and draws every walk, run, ride and drive on an all-time map coloured by how fast you were moving. Zoom out to see the places you have been over the years; zoom in to a single street.

YOUR HISTORY, ON YOUR OWN HUB
Trackex has no account and no cloud of ours. Your iPhone sends your route history to the Trackex hub, a small server you install on your own computer and pair by scanning a QR code. Your history lives where you choose, and we never see it.

DAYS
See each day's route, distance and speed. Delete a day or an area and it is deleted on your hub as well.

APPLE WATCH
Leave your iPhone behind and the watch keeps recording, then hands its points to your iPhone.

APPLE HEALTH
Import the routes of your past workouts from Apple Health to fill in your history. Trackex only reads workout routes and never writes to Health.

GPX IMPORT
Bring in routes from other apps and devices as GPX files.

ZONES
Mark places such as home and work as zones. Points inside them are removed on your devices before anything is uploaded.

TRY IT FIRST
No hub yet? Tap "Try with sample data" on the first screen to explore a fictional history before you set anything up.

PRIVACY
No accounts, no analytics, no advertising, no tracking. Location and Health data go only to the hub you run.

Continued use of GPS running in the background can decrease battery life.
```

## Keywords

```text
location history,GPS,map,travel,route,speed,self-hosted,timeline,journey,places,tracker,trip,logger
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
| Price | Free, no in-app purchases (pending G's answer to plan question 2) |
| Availability | iPhone only; the Watch app ships inside the iPhone app; not on Mac or Vision Pro |
| Licence agreement | Apple's standard EULA |
| Content rights | No third-party content |
| Export compliance | `ITSAppUsesNonExemptEncryption` false in the Info.plist (HTTPS only) |
| Version | 1.0.0 (`Config/Version.xcconfig`) |
