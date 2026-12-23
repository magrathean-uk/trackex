# Acceptance protocol

This protocol is for G, on the iPhone and Apple Watch Ultra 2 running the signed candidate. Record the installation method alongside the build and commit. The phases below can also be used independently. The December field receipt combines the owner checks in one sitting.

Each phase names the master-plan success criteria it shows (SC1 to SC13, listed at the end). Tracking is mechanism A: the watch takes over by itself, with no touch.

## Before you start

- Both devices run the release-candidate build. On the Diagnostics screen of each, confirm the build number and commit match the ones in `docs/acceptance/release-1.md`.
- Location is set to Always, Motion and notifications are allowed, the complication is on the watch face, and both apps are logging diagnostics.
- Keep notes on paper and logs in a private folder, never in the repository. Coordinates never go into this repository.

## December candidate field receipt

Before the sitting, provide an authorised signed candidate, the commit and build manifest, a fresh-install demonstration setup, a synthetic Health fixture and a private place to save the receipt. Run the synthetic fixture first so its progress and completion are observable before any device work.

| Minutes | Check | Record |
|---:|---|---|
| 5 | Install or open the candidate on both devices. | Build, commit, iOS and watchOS versions, installation method and starting upload or Watch batch counts. |
| 8 | Exercise first-run permissions and pair to the designated test hub. | Permission choices, steps requiring touch, and the outcome of pairing and the sample map. |
| 20 | Leave the phone behind with its screen locked, then reunite the devices. | Time and distance to first automatic Watch fix against 300 m, maximum moving gap against 60 s, first fix after an exercised zone exit against 150 m, and whether a route crosses the excluded area. Record manual touches. |
| 10 | Check arrival, queue recovery and alert delivery, and open a busy day. | Delivered and outstanding batch counts, whether the device displayed the expected alert, and time to readable map and day states. |
| 7 | Pan and zoom the large-history map and check large type and Watch legibility. | Responsiveness, observed memory pressure and any unreadable or cut-off control. |
| 5 | Give a disposition for the named build. | Pass, fail or unobserved for each condition, with one named next check for a failure. |

For Health, record fixture count, elapsed time, visible progress, whether another screen stays responsive, and whether progress resumes without duplicates after interruption. If a small naturally occurring workout is already suitable, record the same aggregates during the sitting. Leave any unexercised condition marked unobserved.

Keep only aggregate distance, time, event order, receipt identifiers and counts in the field receipt. Omit coordinates, exported zones, activity descriptions and route screenshots. Store any original diagnostic material in the private pilot records.

## Migration and recovery rehearsal

Before a device candidate, rehearse migration 0022 using synthetic data and a scratch hub. An older app binary is not a supported writer for a database migrated to 0022. Keep a consistent pre-upgrade copy with the writer stopped; if that copy must be restored, either keep writes frozen until it is upgraded again or retain and explicitly replay every later input and deletion in order. A copy alone cannot recover input accepted after it was taken. Do not downgrade or restore the pilot database for this rehearsal.

The focused `WatchMigrationTests.migratedCopyReplaysAndRecoversToTheHub` case starts a hub on loopback, migrates two copies of a seeded 0021 database, uploads the retained legacy marker and queued batch, deletes a day, and checks two same-millisecond Watch identities and a later sequence across replay. It compares canonical local and hub keys in the test and checks aggregate counts. `MigrationTests.failedPointMigrationRollsBack` covers the separate aborted schema transaction. Device acceptance and a rehearsal against safe representative data remain release checks.

With the candidate hub binary built at the path below, run the opt-in case and retain its test output as evidence:

```sh
TRACKEX_TEST_HUB_BINARY="$CLEAN_DEV_BUILDS/trackex/cargo/debug/trackex-hub" scripts/swift-test.sh TrackexE2ETests --filter migratedCopyReplaysAndRecoversToTheHub
```

Confirm the named test ran and passed, with no skip; without `TRACKEX_TEST_HUB_BINARY` it is deliberately disabled. `scripts/gate.sh` builds the hub and sets the variable itself, so a full gate runs this case too. The portable store regression is `scripts/swift-test.sh TrackexStoreTests --filter equalTimestampInstallsAreIndependentlyAcknowledgedAndReplayed`. Run it on both the older baseline and candidate to establish the regression result.

## Phase 1: ordinary use with phone and watch

Condition: carry the phone and wear the watch as normal. Open the app, use the all-time map, the period filter, the colour-by-speed switch and a day view. Let imports (Health workouts, a GPX file, a repeated import) and the hub catch up.

Watch for: the map opening on the all-time hub data with glowing routes; moving points recorded as expected; still periods holding only an arrived and a left marker; the watch staying idle with no false takeover; no notification at all; the hub reachable only over the VPN; where the map shows overlapping sources.

Shows: SC1, SC2, SC5, SC8, SC9, SC10, SC13.

Enough: G decides.

## Phase 2: phone-less outing

Condition: leave the phone behind and go out with the watch only, with no touch on the watch. Afterwards bring phone and watch together again.

Watch for: the touch count; under A, the watch's first point within 300 m of where the phone was left; any gap in the route; the outing appearing on the hub after reunion; every watch point arriving exactly once.

Shows: SC4, SC5.

Enough: G decides.

## Phase 3: Health workout ended with the phone locked

Condition: start a Health workout with a route, end it with the phone locked, and leave trackex unopened. Include a route saved after its workout ended.

Watch for: the route arriving on its own without opening trackex; past workout routes present since first run.

Shows: SC9.

Enough: G decides.

## Phase 4: tracking-stop failure modes

Run each case separately, one at a time, and let the episode end before the next. Each is a distinct episode.

- Phone Location downgraded from Always, then restored.
- Phone Location switched off, then restored.
- Phone app ended (not relaunched by G) and left until iOS or the alert reacts.
- Phone reboot without opening the app, and "exit in background" from Diagnostics without opening the app (both checked separately; tracking should resume).
- Watch restart under A without opening the watch app: the watch shows its own single re-arm notification, and its tap restores tracking.
- Leave the armed, dormant Watch quiet for over an hour. Normal suspension and privacy-zone sleep leave it armed and produce no re-arm prompt. An interrupted active recording can instead ask the user to check recording.

Watch for: exactly one notification per episode; tapping it restores tracking; no second notification while the same episode lasts; no other notification from trackex.

Shows: SC3, SC11.

Enough: G decides.

## Phase 5: still stay inside and outside a zone

Condition: add a zone on the phone's Zones screen over where you will stay. Stay still for a stretch inside it, then leave; stay still for a stretch outside it.

Watch for: no point stored or uploaded inside the zone by phone or watch; GPS asleep inside the zone; the watch's first point after leaving within 150 m of the zone edge; routes starting and ending at the zone edge with no line across the zone at any zoom; no notification during either still period.

Shows: SC6, SC11.

Enough: G decides.

## Phase 6: zone whose purge G declines

Condition: add a zone over a place with old points. When offered, decline to delete the points already inside it.

Watch for: the old points kept, yet the parts of routes inside the zone hidden on the map at every zoom; the offer to delete was made.

Shows: SC7, SC8.

Enough: G decides.

## Phase 7: day deletion while the tunnel is off

Condition: turn the VPN tunnel off, delete a day from its day view, then turn the tunnel on again.

Watch for: the day gone from the phone and the map cache at once; the deletion shown as pending while the hub is unreachable; confirmed once the hub answers; the day not returning after retries, a repeated import or a late watch batch.

Shows: SC8.

Enough: G decides.

## Phase 8: log export

Condition: when G judges the earlier phases sufficient, export the logs of both devices through the share sheet on the Diagnostics screen.

Keep the files in a private folder, never in the repository. The export is the evidence for the acceptance report, together with G's own judgement. Battery has no bar: it is G's judgement in normal use (SC13).

## Success criteria

| Id | Master-plan criterion | Phases |
| --- | --- | --- |
| SC1 | All-time map from the hub, period filter, colour by speed, day view | 1 |
| SC2 | Phone tracking tiers, discarded poor fixes, still markers | 1 |
| SC3 | Tracking resumes after reboot and after iOS ends the app | 4 |
| SC4 | Phone-less outing, 300 m start, no gap, outing on the hub | 2 |
| SC5 | Watch points reach the hub exactly once | 1, 2 |
| SC6 | Nothing inside a zone stored, zone sleep, edge behaviour | 5 |
| SC7 | Map hides route parts inside a declined-purge zone | 6 |
| SC8 | Deletion of days and areas, pending until confirmed, no return | 1, 6, 7 |
| SC9 | Health routes, imports, repeated import adds nothing | 1, 3 |
| SC10 | Hub on the WireGuard address, backup passes integrity check | 1 |
| SC11 | One notification per stop episode, none while still | 4, 5 |
| SC12 | Release candidate identified by build number and commit | Before you start |
| SC13 | Battery is G's judgement | 1, 8 |
