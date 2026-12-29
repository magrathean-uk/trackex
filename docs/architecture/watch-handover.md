# Watch handover

The iPhone records whenever it is with you. The Apple Watch records only when the iPhone has been left behind, and it decides that by itself, with no button to press each time. This page explains how the two decide who records and why a trip is never counted twice. For what you see and tap on the Watch, read the [Apple Watch guide](../guides/apple-watch.md).

## States on the Watch

| Label on the Watch | Meaning |
| --- | --- |
| Tracking off | Tracking has never been turned on on this Watch. The button is **Turn On Tracking**. |
| Armed | Waiting. The Watch listens for the iPhone and for movement. It records no route, and keeps only the recent position it needs to decide when to take over. |
| Tracking | The Watch has taken over and is recording. |
| In a zone | Tracking, but inside one of your zones, so the GPS sleeps and nothing is recorded. |
| Stopped | You tapped **Stop**. Nothing happens until you turn tracking on again. |
| Paused | The Watch restarted while armed and is not tracking. The complication says "Re-arm". Open Trackex on the Watch and tap **Re-arm**. The same state shows when the app ended in the background without a restart, because only the open app can start the location session again; then opening it is enough. |

While the Watch is armed or tracking, the button is **Stop**.

If a permission stops the Watch from recording, the label shows the problem instead of Armed or Tracking: "Location off" (allow location in Settings), "Location not set" (answer the location question), "Location limited" (choose Always for background tracking) or "Precise off" (turn on Precise Location).

## The background session and the icon on the watch face

To take over without you touching it, the Watch app keeps a background location session open from the moment it is armed. watchOS shows the Trackex icon at the top of the watch face while that session runs. This is expected: it means the Watch is ready to take over. Tap **Stop** on the Watch to end the session; the icon goes away and the Watch will not record until you turn tracking on again.

## How the Watch knows the iPhone is there

1. While the iPhone app runs it sends the Watch a heartbeat over the Watch connection. The heartbeat also carries your zones.
2. The Watch counts the iPhone as **present** while the latest heartbeat is fresh. It counts it as **absent** when the latest heartbeat is older than the limit the iPhone sets (5 minutes by default) and no "near" answer (below) arrived in the last 60 seconds.
3. Arming starts the clock. Before the first heartbeat arrives the iPhone counts as present; if none ever arrives, it counts as absent 5 minutes after arming.

A missing heartbeat alone does not prove the iPhone is far away: iOS may simply not have run the app for a while. So the Watch asks before it takes over.

## How the Watch takes over

1. The iPhone counts as absent and the Watch notices movement: a motion report, or a GPS fix with an accuracy of 65 m or better, more than 150 m from where the Watch last heard from the iPhone. Each such fix becomes the place the next one is measured from.
2. The Watch sends the iPhone a presence ping. If the iPhone is reachable, the ping wakes the iPhone app in the background; otherwise it is queued for the next time the app runs. At most one ping goes out per minute.
3. The Watch waits 30 seconds for an answer. The answer carries the iPhone's last known position.
4. The Watch compares that position with its own fix:
   - **Far**: both fixes are at most 30 seconds old and lie more than 150 m apart, plus both accuracies, plus 40 m for every second between the two fixes. The Watch takes over at once.
   - **Near**: anything else. The iPhone counts as present for the next 60 seconds and the Watch does not take over.
5. If no answer comes, a fresh heartbeat ends the wait without a takeover. If nothing at all comes and the Watch is still moving, it takes over.

The iPhone's answer goes over the Watch connection, which can also travel over Wi-Fi and Apple's relay when the two are far apart. That is why getting a reply never counts as "near" by itself: only the positions decide.

## How a Watch recording ends

A recording stretch ends when any of these happens:

- the iPhone sends a heartbeat stamped after the takeover (it is back with you, or its app ran);
- the iPhone answers a ping with a "near" verdict backed by current positions from both devices;
- the Watch has not moved for 10 minutes;
- you tap **Stop**.

The Watch then goes back to Armed, except after **Stop**.

## Zones on the Watch

- Inside a zone the Watch sleeps its GPS ("In a zone") and records nothing.
- If the 30-second wait runs out while the Watch is inside a zone, it does not take over. An iPhone left asleep at home often answers late, and nothing would be recorded there anyway.
- When the Watch then leaves the zone, it takes over at once, so the recording starts near the zone's edge. It counts as outside once a fix lies beyond the edge by more than 20 m plus the fix's own accuracy, so a coarse fix does not start a recording at home.
- A line between two recorded points that would cross a zone is broken there, so the route is never drawn through it. If you leave a zone on the side where you entered it, the line outside does not cross it: the two points are joined when they are at most 10 minutes apart, and nothing marks the pause. The Watch does not report the fixes it dropped in a zone. The gap records on the hub come from areas you deleted.

## After the Watch restarts

The background session does not resume by itself after the Watch restarts. The first time Trackex runs after a restart while it was armed, it shows "Paused" with "Watch restarted. Not tracking." and sends one notification, titled "Watch restarted": "Tap to re-arm tracking." Open Trackex on the Watch once and tap **Re-arm**. Until you do, the Watch will not take over.

## How Watch points reach the hub

1. The Watch stores its points and seals them into numbered batches. Each batch carries the Watch's install identifier and a sequence number that is never reused for different points. The Watch also saves the highest number twice apart from the rest of its data: once beside it, and once in a small file outside the folder that holds the queue. That file holds the identifier and the number, no points, and is not backed up. When the Watch opens its data:
   - if a saved number is higher than the data's own counter, an older copy came back, and the counter goes on from the saved number. The point the copy was still holding back is queued as it is, even if it was sent before (the iPhone keeps one copy of a repeat under the same identifier), and the break in the line comes after it;
   - if the file outside the folder is missing (data from an earlier version, or a copy of the folder in a new installation) or names another identifier, the Watch takes a new identifier once. It does this also on the first launch after an update from an earlier version.

   The saved numbers count batches, not points. A copy taken after the latest batch was sealed has the same number, so the Watch cannot tell it from the current data: points that were not yet in a batch can be missing without a break in the line.

   If that file came back together with the data, or an earlier version ran after an old copy came back, the Watch may only notice once the iPhone acknowledges a number above its counter. It then takes a new identifier without adding a break, and a batch whose reused number is at or below the acknowledged one can be lost before that. It also takes a new identifier if it cannot read its data any more. In all these cases it keeps every batch it still has, except points inside your current zones and those whose accuracy leaves open whether they are inside. A point dated outside the years 1 to 9999, which an earlier version could store, is left out so that the other points can be sent; a copy stays on the Watch. Erasing the Watch removes both.
2. It queues each batch to the iPhone over the Watch connection.
3. The iPhone stores the points, marks them with source `watch`, adds them to its outbox, and acknowledges the highest sequence number it has committed.
4. The Watch removes acknowledged batches. A batch that was not acknowledged is sent again.
5. The iPhone uploads Watch points to the hub with its own. The Watch never talks to the hub.

## Why nothing is counted twice

Three rules, at three levels:

1. **Only one device records at a time.** The Watch records only while it counts the iPhone as absent, and stops as soon as the iPhone shows up again.
2. **Each point is stored once.** The iPhone records each Watch batch by install and sequence number, so a batch sent twice is stored once. The hub identifies every point by install, time and source and keeps the first copy, so an upload repeated after a lost reply adds nothing.
3. **Overlaps are drawn once.** When the iPhone and the Watch both have points for the same moment (for example during a handover), the hub draws the day's route from the higher-priority source. A point is hidden when a point of a higher-priority source lies within 120 seconds of it. The order is: iPhone, Watch, Health, GPX, then other uploads. The day's route and its distance come from the points that remain. The line also breaks where the source changes, so the iPhone's and the Watch's tracks are never joined into one straight jump.

If the Watch does not take over when you expect, see [Troubleshooting](../guides/troubleshooting.md).
