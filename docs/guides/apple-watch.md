# Apple Watch

The Watch app keeps recording when you leave your iPhone behind. It hands what it recorded to your iPhone, and the iPhone uploads it to your hub. You need the iPhone app first; the Watch app comes with it and needs the paired iPhone.

## What it does

- **Armed.** You turn tracking on once on the Watch. From then on it is armed: it holds a background location session, and records nothing while your phone is with you.
- **Takeover.** If your phone has been silent for a few minutes (the default is five) and the Watch is moving, the Watch asks the phone whether it is near. If the phone answers that it is far away, or does not answer within 30 seconds while the Watch is still moving, the Watch starts recording by itself. You press nothing. Inside a zone it waits instead, and takes over when you leave.
- **Handover.** The Watch keeps its points until the iPhone confirms it has saved them, then the iPhone uploads them like its own. When the phone is back in touch, the Watch passes them over.
- **No double counting.** If the phone and the Watch both recorded the same stretch, the hub hides a Watch point that lies within 120 seconds of a phone point, so a walk you made with both is counted once.
- **Zones.** Inside a [zone](zones-and-privacy.md) the Watch sleeps and records nothing.

Armed, the Watch app holds a location session so that it can take over. While that session runs, watchOS shows the Trackex icon at the top of the watch face. That is the system's own indicator that an app is using your location in the background. **Stop** on the Watch ends the session and the icon goes.

## Turn tracking on

1. Open Trackex on the Watch.
2. Choose **Turn On Tracking**.
3. The first time, allow location, and allow notifications so that Trackex can tell you if tracking stops. Choose Always for location and keep Precise Location on, as on the phone.

The screen now shows **Armed**. When tracking is off, tapping the complication starts it, and after a restart it re-arms. While the Watch is armed or tracking, a tap only opens the app, so use **Stop** there.

If the Watch cannot record, the first caption line says what to fix: **Allow location in Settings**, **Allow location to record** (the location question was not answered: choose **Stop**, then **Turn On Tracking** to see it again), **Choose Always for background tracking** or **Turn on Precise Location**.

## The screen

One state word, a glyph, two caption lines and one button.

| Word | Meaning | Button |
| --- | --- | --- |
| **Tracking off** | Tracking is off | **Turn On Tracking** |
| **Armed** | Waiting. The phone is with you, or silent while you are still | **Stop** |
| **Tracking** | The Watch is recording | **Stop** |
| **In a zone** | Inside a zone: resting | **Stop** |
| **Stopped** | You pressed Stop | **Turn On Tracking** |
| **Paused** | The Watch restarted, or the app ended in the background, and it is not tracking (the complication says **Re-arm**) | **Re-arm** |
| **Location off**, **Location not set**, **Location limited** or **Precise off** | The Watch cannot record until you fix the location setting | **Stop** |

The first caption line tells you what the Watch knows about the phone: **Phone with you**, **Checking for phone**, **Phone left behind** (the Watch is recording because of it), **Phone is elsewhere** (the Watch took over and the phone has since come back in touch from somewhere else) or **Not heard from phone**, with the time it last did (the Watch is not recording, and the phone may be in the next room). After a restart it says **Watch restarted. Not tracking.** If only the app ended in the background, for example after an update, one notification says **Tracking paused**, and opening Trackex on the Watch is enough: tracking carries on.

The second line is the handover: **312 waiting · last 10:42**, **312 waiting · none handed over**, **All handed over · 10:42** or **Recent points not saved yet**. It stays out of the way until there is something to say, so a Watch that has recorded nothing shows no handover line. If notifications are off, it says **Allow notifications in Settings** instead, unless points are waiting.

## After the Watch restarts

After a restart the Watch is not tracking until you re-arm it, and re-arming needs the app opened once.

1. After a restart, open Trackex on the Watch once.
2. The screen shows **Paused** and **Watch restarted. Not tracking.** Choose **Re-arm**. The state goes back to **Armed**.

Trackex sends a notification after a restart that says so (the iPhone app's Watch page says: *The watch restarted and is not tracking. Open Trackex on the watch and tap Re-arm.*). Tapping it, or the complication, also re-arms. Until then the complication reads **Re-arm** and **Tap to restore tracking**.

## Stopping

Choose **Stop** on the Watch. The Watch stops recording and the icon at the top of the watch face goes. Choose **Turn On Tracking** when you want it again. Sample data ([sample-data.md](sample-data.md)) needs the Watch stopped first.

**Reset Trackex** on the iPhone stops the Watch and erases its Trackex data as well. The iPhone reaches one Watch at a time. If you use a second Watch, it keeps its data until you next use it with the iPhone. The iPhone then takes nothing recorded before the reset from it and has it erase first.

## The complication

Add the Trackex complication to your watch face to see the state at a glance and to tap into the app. It never shows a number of points. There are four shapes:

| Shape | Shows |
| --- | --- |
| Circular | The state's glyph alone |
| Corner | The glyph and the state, shortened where it is long (**Zone**, **Off**, **Limited**) |
| Rectangular | The glyph and the state. A second line says what to do, for example **Allow location in Settings**, or **Points waiting** |
| Inline | The glyph and **Trackex · Tracking**, with the state that applies |

## On the iPhone

**Settings > Watch** shows:

| Row | Meaning |
| --- | --- |
| **State** | What the Watch last reported, marked **last known** if a tracking Watch has been silent for long |
| **Last report** | When it reported |
| **Last heard from watch** | When the phone last heard from it |
| **Sent, not yet saved** | How many groups of points the Watch has sent that the phone has not saved. Recent points may still be on the Watch |

The page ends with a note saying what the Watch does and why its icon shows on the watch face while armed. Before the Watch has ever reported, the page says **Not heard from the watch yet** and to open Trackex on the Watch once. A line in amber says **Not heard from the watch for N hours. It may not be tracking.** if a Watch that was recording has been silent for a long time. **Settings** also shows the Watch's state in the **Tracking** group.

## If it does not work

See [troubleshooting.md](troubleshooting.md#the-apple-watch).
