# Pilot protocol

History: since M04-T05 (20 Nov 2026) mechanism A is the only one built and the pilot test zone is gone; steps below that set the mechanism or a watch or phone test zone describe the pilot builds only. The same goes for Q3: a background refresh of the released app takes no fix of its own. Zone checks now use a real zone from the Zones screen.

This protocol is for G, on the iPhone and Apple Watch Ultra 2 running the instrumented pilot build. It gives phases and conditions only. There are no durations or schedules: G decides when a phase has produced enough to judge, and moves on, repeats it or skips it.

The questions are the nine on-device questions of M01 (Q1 to Q9):

1. A dormant watch location session stays alive with the phone present and absent, and what ends it.
2. The watch notices the phone is absent and starts full tracking without a touch (A).
3. A watch background refresh task can obtain a location fix.
4. The Action button or a complication tap starts tracking in one press (B).
5. The watch takes fixes from the phone or its own GPS when the phone is near.
6. A watch-to-phone transfer wakes the phone app, and every point the watch kept reaches the phone exactly once.
7. After a watch restart, the watch app runs again without being opened, posts its one re-arm notification, and the tap re-arms tracking.
8. The watch sleeps its GPS inside a zone and recovers on leaving.
9. How far G moved after iOS ended the phone app before iOS relaunched it (sets the radius of the phone's not-running alert).

## Before you start

- Both devices run the same build. On the hidden Diagnostics screen of each, confirm the build number and commit match.
- On the phone, open Status from the map bar and tap its build line five times to open Diagnostics. On the watch, hold the status word for one second to open Diagnostics; ordinary taps keep their usual behaviour.
- The phone's Diagnostics screen no longer sets a mechanism or test zone (mechanism A only); use a real zone from the Zones screen and check the phone zones in watch Diagnostics before leaving the phone behind.
- The phone no longer has a phase stepper (removed after mechanism A was chosen, DEC-053); phase markers are optional and the report summarises an unmarked log as one window.
- Location is set to Always, Motion and notifications are allowed, and the complication is on the watch face.
- Both apps are logging diagnostics. Logs are exported only in the last phase and are kept outside the repository (see Phase 8).
- Note on paper, not in the repository, where the phone was left and where the watch's first point appeared. Coordinates never go into this repository.

## Phase 1: mechanism A, phone carried

Condition: set the watch to mechanism A on the Diagnostics screen, arm it, and carry the phone with you as normal.

Watch for: any false takeover, meaning the watch starts full tracking while the phone is present; whether the dormant session stays alive; where fixes come from while the phone is near.

Answers: Q1 (phone present), Q5, and the false-takeover side of Q2.

Enough: G decides. Stop when you can judge whether false takeovers happen and whether the dormant session survives.

## Phase 2: phone-less outings under A

Condition: mechanism A armed. Leave the phone behind and go out with the watch only. Repeat for as many outings as G wants, including some where the phone is left indoors and some where it is left inside a zone.

Watch for: whether tracking starts with no touch; how far from the phone the watch's first point is; any gap in the route; whether the dormant session ends and why; whether a background refresh task obtains a fix.

Answers: Q1 (phone absent, what ends it), Q2, Q3, and the takeover, gap and sync inputs for A.

Enough: G decides.

## Phase 3: phone-less outings under B

Condition: set the watch to mechanism B. Leave the phone behind, then start tracking with one press of the Action button, or one tap on the complication. Try both starts.

Watch for: whether one press is enough; whether the nudge appears when the phone seems missing; whether tracking stops on its own when the phone returns; any gap in the route.

Answers: Q4, and the touch, gap and sync inputs for B.

Enough: G decides.

## Phase 4: phone-less stay in and departure from a test zone

Condition: set a test zone on the Diagnostics screen around a place you can stay in. Go there phone-less, stay inside, then leave. Do this under the mechanism G is leaning towards, and again under the other if G wants a comparison.

Watch for: whether the watch stops full-accuracy GPS once it is inside; whether it recovers on leaving; how far from the zone edge its first point after leaving is.

Answers: Q8.

Enough: G decides.

## Phase 5: one watch restart without opening the watch app

Condition: mechanism A armed. Restart the watch and do not open the watch app. Carry on as normal.

Watch for: whether the watch app runs again by itself; whether exactly one re-arm notification appears; whether tapping it opens the app and re-arms tracking; whether a second launch in the same episode stays silent.

Answers: Q7.

Enough: G decides. One restart is the planned case; repeat only if the result is unclear.

## Phase 6: one "exit in background" of the phone app, then a walk

Condition: on the phone's Diagnostics screen choose "exit in background", then take a walk without opening the phone app.

Watch for: when iOS relaunches the phone app and how far you had moved by then. The log holds no position, so note the distance yourself.

Answers: Q9.

Enough: G decides. One walk is the planned case; repeat only if the relaunch did not happen or the result is unclear.

## Phase 7: one transfer to a phone app that iOS had ended

Condition: with the phone app ended by iOS (not opened since), have the watch hand over points from an outing made while the phone app was not running.

Watch for: whether the transfer wakes the phone app; whether every point the watch kept reaches the phone exactly once, with none lost and none doubled.

Answers: Q6.

Enough: G decides.

## Phase 8: log export

Condition: when G judges the earlier phases sufficient, open both apps and choose "Export logs" on the phone's Diagnostics screen. It requests the watch logs and waits for them before opening the share sheet; the received files are kept under `watch-logs`. If the logs do not arrive, keep both apps open and retry. "Export logs to phone" in watch Diagnostics also sends the watch logs.

Keep the exported files in a private folder, never in the repository. Do not paste coordinates into any repository file.

Answers: nothing by itself. It supplies the evidence from which the report answers Q1 to Q9, and G then chooses mechanism A or B on what G experienced.

## Question coverage

| Question | Phases |
| --- | --- |
| Q1 | 1, 2 |
| Q2 | 1, 2 |
| Q3 | 2 |
| Q4 | 3 |
| Q5 | 1 |
| Q6 | 7 |
| Q7 | 5 |
| Q8 | 4 |
| Q9 | 6 |
