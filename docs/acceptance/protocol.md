# Acceptance protocol

This protocol is for G, on the iPhone and Apple Watch Ultra 2 running the release-candidate on-device build (installed directly with `tools/release/install-device.sh`, DEC-015; TestFlight is not used). It gives phases and conditions only. There are no durations or schedules: G decides when a phase has produced enough to judge, and moves on, repeats it or skips it.

Each phase names the master-plan success criteria it shows (SC1 to SC13, listed at the end). Tracking is mechanism A: the watch takes over by itself, with no touch.

## Before you start

- Both devices run the release-candidate build. On the Diagnostics screen of each, confirm the build number and commit match the ones in `docs/acceptance/release-1.md`.
- Location is set to Always, Motion and notifications are allowed, the complication is on the watch face, and both apps are logging diagnostics.
- Keep notes on paper and logs in `~/dev/machine/records/trackex/acceptance/`, never in the repository. Coordinates never go into this repository.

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

Keep the files in `~/dev/machine/records/trackex/acceptance/`, never in the repository. The export is the evidence for the acceptance report, together with G's own judgement. Battery has no bar: it is G's judgement in normal use (SC13).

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
