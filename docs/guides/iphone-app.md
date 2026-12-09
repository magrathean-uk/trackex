# The iPhone app

Trackex has three tabs: **Map**, **Days** and **Settings**. The app is dark only. Distances and speeds are in kilometres or miles, following your iPhone's region.

To follow along without a hub, use the sample data: fictional trips in San Jose ([sample-data.md](sample-data.md)).

## Map

The Map tab is your whole history on one map, edge to edge. There is no filter and no toolbar. Every route you have recorded is drawn, coloured by how fast you were moving.

- Pan and zoom as in any map. Zoom out to see the places you have been over the years, and zoom in to one street. The hub builds the map tiles, so a large history stays quick.
- **Tap a route** to open that day ([Day](#day)). Go back and the map reads the history again, so a day you deleted is gone.
- **Brighter routes have more visits.** A road you travel every day glows more than one you drove once.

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
| **Your first recorded day will appear here.** | Nothing is recorded yet |
| **Showing saved history**, or a reason such as **Offline: showing cached history** | The map is drawn from the copy on the phone because the hub cannot be reached right now |
| **Offline. Check your connection and try again.** or **Map history could not be loaded.**, with **Try Again** | The map could not be read |
| **Hub history is held during recovery** | The hub is restoring or checking its history ([maintenance.md](../hub/maintenance.md#managed-recovery)) |
| A **Pair** card | The phone is not paired, or the pairing was lost. **Pair Again** appears when it was lost ([pairing](../hub/pairing.md)) |
| **Sample data** | You are looking at the sample ([sample-data.md](sample-data.md)) |

## Days

The Days tab lists every day you have recorded, newest first, in month groups. Each row has the date, a thumbnail of the route and three readings: distance, duration and top speed. Pull down to refresh.

At the top a summary shows **This month**, **This year** and **Records**: **Longest day**, **Fastest** and **Most days in a row**. While the hub is catching up a figure reads **Updating**.

If the hub cannot be reached, Days shows **Showing saved days** with the reason and when the copy was saved. Pairing problems add **Open Settings > Hub**.

## Day

Tap a day on the Map or in Days to open it. The route fills the screen. Buttons step to the **Previous day** and **Next day**, and a back button returns to where you came from. The readings are:

| Reading | Meaning |
| --- | --- |
| Distance | the day's total distance |
| Duration | the day's total time |
| Max speed | the highest recorded speed |
| Mean speed | the average speed |

The round chart button at the bottom right opens **Day details**:

- **Date**, and **Saved copy** when the day comes from the copy on the phone.
- **Speed over time**: a chart for the day. Drag across it to read the speed at that moment. The speed key sits below it.
- **Export GPX**: saves or shares the day as a file ([import-and-export.md](import-and-export.md#export-a-day-as-gpx)).
- **Delete This Day**: asks **Delete this day?** and says every point of the day is removed from this phone and from the hub ([import-and-export.md](import-and-export.md#delete-a-day)).

Choose **Done** to close the sheet.

## Settings

Everything else is in Settings, on one scrolling page.

**The card at the top** says what tracking is doing:

| It says | Meaning |
| --- | --- |
| **Recording** | Location tracking is on |
| **Sleeping in a zone** | You are inside a zone. Recording resumes when you leave |
| **Restoring zones** | Nothing inside your zones is recorded until they are back |
| **Checking tracking** | The app is reading the phone's tracking state |
| **Stopped** | Tracking has stopped. The line under it says why, for example **Location is set to While Using**, **Location is off**, **Precise location is off**, **Location is not set up** or **Recording is paused**. **Fix** opens the iPhone's settings for Trackex, or re-arms tracking after a pause |
| **Sample data** | Recording and uploads are off |

**Tracking**

- **Watch**: the Apple Watch's state, when it last reported and how many batches it has sent that are not yet saved ([apple-watch.md](apple-watch.md)).
- **Zones**: how many places are never recorded ([zones-and-privacy.md](zones-and-privacy.md)).
- **Stop alerts**: only shown while the notification is off or was never asked. Tap it to allow, or to open the iPhone's settings.

**Sync and hub**

- **Waiting**: points still on the phone. **Held back**: points the hub refused. **Deletions**: deletions the hub has not confirmed. **Last upload**: when.
- **Hub**: the hub's **Address**, the **Pairing** state and how long it lasts, **Test Connection**, and **Pair Again**. Pair Again asks first and removes the pairing from this iPhone only; your history on the hub is not touched, and you need a new invitation.
- **Upload details**: **Queue**, **Last upload**, **History** and **Pending deletions**. If the hub refused something, a **Held back** group offers **Send Again**.
- A line saying **Cannot reach your hub. Check your VPN.** appears when points are waiting and the hub has been unreachable for ten minutes ([away-from-home.md](../hub/away-from-home.md)).

**Data**

- **Import Health**, **Import GPX**, **Export GPX** and **Delete a day** ([import-and-export.md](import-and-export.md)).

**Advanced**

- **Diagnostics** appears only in test installs. It is hidden in the App Store version.

**About**

- **Build**, **Licences** (every open-source component), **Privacy**, **Support** and **Source code** (the public repository). The last three open in Safari.

## If it does not work

See [troubleshooting.md](troubleshooting.md): the Map stays empty, nothing uploads, **Stopped** will not clear, or the hub says the pairing expired.
