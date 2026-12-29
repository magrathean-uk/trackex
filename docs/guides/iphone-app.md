# The iPhone app

Trackex has three tabs: **Map**, **Days** and **Settings**. The app follows your iPhone's light or dark appearance; the map itself is always dark. Distances and speeds are in kilometres or miles, following your iPhone's region.

To follow along without a hub, use the sample data: fictional trips in San Jose ([sample-data.md](sample-data.md)).

## Map

The Map tab is your whole history on one map, edge to edge. There is no filter and no toolbar. Every route you have recorded is drawn, coloured by how fast you were moving.

- Pan and zoom as in any map. Zoom out to see the places you have been over the years, and zoom in to one street. The hub builds the map tiles, so a large history stays quick.
- **Tap a route** to open that day ([Day](#day)). Go back and the map reads the history again, so a day you deleted is gone.
- **Brighter routes have more visits.** A road you travel every day glows more than one you drove once. Where routes overlap, each keeps its own speed colour: the faster stretch is not painted over by a slower one.
- Lines are thinner when you zoom out, so town and road names stay readable, and thicken as you zoom in.
- **Show My Routes** appears at the bottom right when no route is in view. Tap it to frame your whole history again. It never shows your own position.

### The speed key

The **Route speed** key sits at the bottom left, with the unit (km/h or mph). Tap it to open the full key and tap again to close it.

| Word | Colour | Speed in km/h | Speed in mph |
| --- | --- | --- | --- |
| Walk | blue-violet | under 7 | under 4 |
| Run | pink | 7 to under 15 | 4 to under 9 |
| Cycle | green | 15 to under 35 | 9 to under 22 |
| Drive | pale blue | 35 to under 90 | 22 to under 56 |
| Fast | lime | 90 and over | 56 and over |
| No speed recorded | amber | | |

The words describe typical speeds only. Speed alone cannot tell a fast cyclist from a slow driver. A route changes colour along its length as your speed changes.

### Notices above the map

| Notice | Meaning |
| --- | --- |
| **No recorded days yet.** | Nothing is recorded yet |
| **Showing saved history**, or a reason such as **Offline: showing cached history** | The map is drawn from the copy on the phone because the hub cannot be reached right now |
| **Offline.** or **Map history could not be loaded.**, with **Try Again** | The map could not be read |
| **Hub history is held during recovery** | The hub is restoring or checking its history ([maintenance.md](../hub/maintenance.md#managed-recovery)); managed recovery is experimental |
| **Your routes come back once the hub confirms the latest change.** | A large history is drawn from the hub's map tiles. While a deletion is waiting for the hub to confirm it, the map shows only today until the tiles return |
| **Recording is on hold until your zones are set up.** | Recording waits for your zones to be restored or set aside ([zones-and-privacy.md](zones-and-privacy.md#after-a-reinstall)). Settings carries the same hold as a **Recording on hold** badge |
| A **Pair** card | The phone is not paired, or the pairing was lost. **Pair Again** appears when it was lost ([pairing](../hub/pairing.md)) |
| **Sample data** | You are looking at the sample ([sample-data.md](sample-data.md)) |

## Days

The Days tab lists every day you have recorded, newest first, in month groups. Each row has the date, a thumbnail of the route and three readings: distance, duration and top speed. Pull down to refresh. The calendar button at the top goes to a date: choose one and the list moves to the nearest day you recorded.

At the top a summary shows **This month**. Tap **This year and records** below it for **This year**, **Longest day**, **Fastest** and **Most days in a row**. While the hub has not confirmed the deletion of an area or the undo of an import, the summary reads **Updating**.

If the hub cannot be reached, Days shows **Showing saved days** with the reason and when the copy was saved. Pairing problems add **Open Settings > Hub**. **History is held** means that the days are withheld until they can be checked with the hub; the line below it says what is missing.

## Day

Tap a day on the Map or in Days to open it. The route fills the screen. Buttons step to the **Previous day** and **Next day**, and the iPhone's own Back button at the top returns to where you came from. Each trip on the day has a ring where it started and a square where it ended. A mark that would sit inside a zone or an area you deleted is left out, so a trip from home shows only its end. The readings are:

| Reading | Meaning |
| --- | --- |
| Distance | the day's total distance; a stray position that nothing could have reached in the time is left out |
| Duration | the day's total time |
| Max speed | the highest recorded speed |
| Mean speed | the average speed |

The round chart button at the bottom right opens **Day details**:

- **Date**, and **Saved copy** when the day comes from the copy on the phone.
- **Speed over time**: a chart for the day. Drag across it to read the speed at that moment; a dot on the map above shows where you were, except inside a zone or an area you deleted. The speed key sits below it.
- **Export GPX**: saves or shares the day as a file ([import-and-export.md](import-and-export.md#export-a-day-as-gpx)).
- **Delete This Day**: asks first, naming the date (**Delete <date>?**), and says every point of the day is removed from this phone and from the hub ([import-and-export.md](import-and-export.md#delete-a-day)).

Tap the close button at the top right to close the sheet.

## Settings

Everything else is in Settings, on one scrolling page.

A red badge on the Settings tab shows when tracking has stopped; **Recording on hold** is the badge when recording waits for your zones. It also shows when points have not reached your hub for a day.

**The card at the top** says what tracking is doing:

| It says | Meaning |
| --- | --- |
| **Recording** | A point has been saved since tracking started. The line under it says when the last one was |
| **Location received** | A location has arrived, but no point has been saved yet |
| **Waiting for a location** | Tracking is on, but no location has arrived yet |
| **Starting** | Tracking is restarting. This can take up to half a minute |
| **No location received** | Tracking restarted but no location arrived. **Fix** tries again |
| **Not started** | Tracking has not started on this iPhone |
| **Sleeping in a zone** | You are inside a zone. Recording resumes when you leave |
| **Recording on hold** | Trackex is waiting for your zones; nothing is recorded until they are back or you start without them |
| **Checking tracking** | The app is reading the phone's tracking state |
| **Stopped** | Tracking has stopped. The line under it says why, for example **Location is set to While Using**, **Location is off**, **Precise location is off**, **Location is not set up** or **Recording is paused**. **Fix** opens the iPhone's settings for Trackex, asks for Location when it was never asked (**Location is not set up**), or re-arms tracking after a pause |
| **Sample data** | Recording and uploads are off |

Under the card, **Background App Refresh is off. Recording may not resume by itself.** shows while that iPhone setting is off for Trackex. Recording still works, but iOS may not start Trackex again after closing it in the background. **Open iPhone Settings** takes you there.

**Tracking**

- **Watch**: the Apple Watch's state, when it last reported and how many groups of points it has sent that are not yet saved ([apple-watch.md](apple-watch.md)).
- **Zones**: how many places are never recorded ([zones-and-privacy.md](zones-and-privacy.md)).
- **Stop alerts**: only shown while the notification is off or was never asked. Tap it to allow, or to open the iPhone's settings.

**Sync and hub**

- **Hub**: shows **Paired**, or why it is not. Open it for the hub's **Address** (with a copy button), the **Pairing** state and when the current term ends (a pairing renews itself while you use it), **Test Connection**, and **Pair Again**. Pair Again needs a new invitation and keeps the current pairing until the new one replaces it. **Unpair** (in red) asks first. It asks the hub to revoke this iPhone's access and removes the pairing from the iPhone, also when the hub does not answer; the page then says how to revoke it on the hub. Your history on the hub is not touched by either.
- **Upload details**: the row says how things stand, with a count when it is not zero: **12 waiting**, **3 not sent**, **1 deletion waiting**, or **Up to date**. Open it for **From Apple Watch** (points the Watch has not handed over), **On this iPhone** (points and uploads waiting for the hub), **Deletions waiting**, **Last upload** and **History**. If the hub refused something, a **Not sent** group lists **Points**, **Operations** and the **Hub reason**, and offers **Send Again** for the points and for a refused import undo. Points in an area you deleted stay held and are never sent. **Not confirmed on the hub** lists the days removed from this iPhone whose deletion was set aside without the hub's confirmation, each with a button that asks for it again after you confirm. **Send History Again** queues every point stored on the iPhone for upload once more, for a hub that lost history. It does not show for a hub with managed recovery.
- A line saying **Cannot reach your hub.** and what to check appears when points are waiting and the hub has been unreachable for ten minutes. A VPN is mentioned only when the hub's address is not on your local network ([away-from-home.md](../hub/away-from-home.md)). After a day, one notification says **Uploads are waiting**.
- A pairing lasts 180 days at most. For its last two weeks the **Hub** row says **Pair again before** and the date in a warning colour, the Map shows a **Pair Again** card, and one notification says **Pair again soon**. Another says **Pairing ended** when the hub no longer accepts the iPhone.

**Data**

- **Import Health**, **Import GPX**, **Export GPX** and **Delete a day** ([import-and-export.md](import-and-export.md)).

**Advanced**

- **Diagnostics** appears only in test installs. It is hidden in the App Store version.

**About**

- **Version** (for example `2027.1.0 (8)`), **Licences** (every open-source component), **Privacy**, **Support** and **Source code** (the public repository). The last three open in Safari.

**Reset**

- **Reset Trackex** asks before erasing the iPhone and Watch apps' data and returning to Welcome. Your hub keeps its history. See [Reset Trackex](import-and-export.md#reset-trackex).

## If it does not work

See [troubleshooting.md](troubleshooting.md): the Map stays empty, nothing uploads, **Stopped** will not clear, or the hub says the pairing expired.
