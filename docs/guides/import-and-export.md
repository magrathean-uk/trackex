# Import, export and deleting history

Add old history from Apple Health or GPX files, save a day as a GPX file, and delete a day or everything.

Import and export are off while [sample data](sample-data.md) is shown. Zones apply to all of this ([zones-and-privacy.md](zones-and-privacy.md)): points inside a zone are never imported.

## Import routes from Apple Health

Trackex reads the routes of your workouts from Health, only to read. It never writes to Health.

1. Open **Settings > Import Health**. The **Apple Health** section explains it.
2. The first time, choose **Allow Health and Import**, and allow Trackex to read your workout routes in the Health sheet.
3. Trackex checks the routes (**Checking Health routes**), then shows **Health import preview**:

   | Line | Meaning |
   | --- | --- |
   | Workout routes, Points, Dates | What it found |
   | Would be added | What will be kept |
   | Dropped in zones | Left out because they are inside a zone |
   | Dropped by deletions | Left out because you deleted that day or area |
   | Duplicates | Already in your history |
   | Overlaps a route you already have | Left out because another recording covers that time ([more](#two-recordings-of-the-same-trip)) |
   | Routes that could not be read | Health could not read them now |
   | Skipped (unusable or inaccurate) | Points too poor to use |

4. Choose **Import**, or **Cancel** (nothing is imported). **Import** also turns on automatic import: from then on Trackex adds the route of every new workout in the background and uploads it to your hub. If there is nothing to import yet, the button is **Turn On** and does only that. To stop it, turn off access for Trackex in iPhone Settings > Health > Data Access & Devices > Trackex; [Reset Trackex](#reset-trackex) stops it too. While it runs, you can use the app. If Trackex is closed, it carries on from where it stopped next time. **Cancel Import** stops it after the current route and keeps what is already imported.
5. Later, **Import Health Routes Now** checks again.

If no routes appear, check iPhone Settings > Health > Data Access & Devices > Trackex.

The section says when new routes are not coming in by themselves and why, for example because the hub is too old to undo an import or because the last import failed.

A route is filed under the time zone its workout was done in. If Health does not have it, Trackex takes the time zone it recorded itself within six hours of the workout. If there is none either, it uses the one your iPhone is in now, and the preview says for how many routes. Such a route from a trip can land on another hour or day. Routes imported before this was added keep the time zone they were given.

If Health cannot read one route, Trackex imports the others and tries that one again at later imports. After three failed tries, each at least 20 hours after the one before, it leaves the route out.

If zones or deleted days change between the preview and **Import**, or Trackex cannot check them, it imports nothing and asks you to preview again. If that happens while routes are going in, it stops there, keeps what is already imported and asks the same.

## Import GPX files

1. Open **Settings > Import GPX**.
2. Under **Files**, choose **Choose GPX Files** and pick one or more `.gpx` files. A file can be up to 25 MB, and the files you preview together up to 50 MB. A bigger file is refused with a message to split it, and a file that would take the set past 50 MB is left out; choose fewer files at a time.
3. Trackex shows **Preview: <file name>** with **Tracks** and the same lines as above. Nothing is imported until you confirm.
4. Choose **Import**.

Files go in one at a time, in the order shown. **Cancel Import** stops after the block of points in hand. A cancel or a failure keeps what is already imported and does not start the later files. If zones or deleted days change while files are going in, Trackex stops, shows a new preview of the remaining files and waits for you to choose **Import** again.

Importing the same file again does not add the same points twice. If an import did not finish, for example because Trackex closed, choose the same file again to add what is missing.

**Recent imports** marks an import that did not finish as **Incomplete**. A later import of a file clears the mark only if it goes in whole, has the same name and number of points, and holds every point the unfinished import stored, at the same time and place. Another recording that merely shares the name and number of points does not clear it. If you have deleted any point that the unfinished import stored, Trackex can no longer compare the two, so the mark stays even after you import the whole file again. Deleted points stay deleted.

## Two recordings of the same trip

If a Watch workout and another app both saved a route for one run, or two GPX files hold the same trip, Trackex keeps the recording it already has. It leaves out the part of the other one that covers the same time, and adds what lies before or after it as a line of its own. The preview and the result count the points left out under **Overlaps a route you already have**. A route covered from start to end adds nothing. This applies between two Health routes and between two GPX files. Where a Health route and a GPX file overlap, both are stored and the map shows the Health route.

Earlier versions joined two such recordings into one line that jumps between them, which made the day's distance too long. If the two came in with separate imports, undo one of them under **Recent imports**, and the other is left as one line. If both came in with one import, undoing it removes both. Undo is permanent for the points it removes: importing them again does not bring them back.

## Undo an import

**Recent imports**, on the same screen, lists the newest ten imports. Each tap on **Show More** lists up to 100 older ones. Choose **Undo Import** on one. Trackex asks **Undo <name>?** and says it removes the points that import added, from this iPhone and from the hub. It removes only those points. They disappear from the iPhone at once; clearing a large import from its storage takes a little longer, no other import can start until it is done, and if Trackex closes meanwhile it carries on next time. The hub removes them when Trackex next reaches it, and the row says **Pending** until then.

## Export a day as GPX

1. Open the day on the Map or in Days, then the **Day details** button, then **Export GPX**. Or open **Settings > Export GPX**, choose the day, and the details open for you.
2. Choose where to save or share the file.

The file is GPX 1.1. It leaves out points inside your zones and in areas you have deleted. If they leave nothing to share, Trackex says **Nothing to export**. If making the file fails, it says **No GPX file could be made**, and you can try again.

For a month, a year or your whole history in one file, run `trackex-hub export` on the hub's computer ([command reference](../hub/cli.md#export)).

## Delete a day

1. Open the day, then **Day details**, then **Delete This Day**. Or open **Settings > Delete a day** and choose the day.
2. Trackex asks **Delete <date>?**. Check the date and choose **Delete**. Every point of the day is removed from this phone and from the hub.

The phone removes the day at once and queues the deletion for the hub, which applies queued deletions in order. Until it confirms, the day shows **Deletion pending on hub**, and **Settings > Upload details** counts it under **Deletions waiting**. Then it shows **Deleted on the hub**. If the hub is away, the deletion waits. If the hub refuses the deletion, or the phone cannot send it safely, the day says that the hub has not confirmed it, and **Upload details** lists it under **Not confirmed on the hub**. Trackex does not send that deletion again by itself: choose **Delete Again** on the day, or the day's button in **Upload details**, and confirm to ask the hub once more. More is in [troubleshooting.md](troubleshooting.md#a-deletion-the-hub-has-not-confirmed).

## Delete an area

Save a zone over the place and choose **Delete Points** when Trackex asks **Delete or keep the points inside this zone?** ([zones-and-privacy.md](zones-and-privacy.md#points-you-have-already-recorded)). That deletes every point inside the circle, from the phone and the hub. You can delete the zone afterwards if you do not want to keep hiding that place.

## Reset Trackex

Open **Settings**, scroll to the bottom, tap **Reset Trackex** and confirm. Trackex stops recording, removes its history, unsent points, caches, diagnostics and settings from the iPhone, and removes the hub pairing and the iCloud Keychain copy of your zones. The app returns to Welcome. Trackex also stops and erases its data on your Apple Watch. If the Watch is out of reach, the app tells you that the erase will happen when it next connects. The iPhone reaches one Watch at a time. If you use a second Watch, it keeps its Trackex data until you next use it with this iPhone; it is erased then, before the iPhone takes any points from it.

Your hub keeps its history. Your original Health data and GPX files saved elsewhere stay where they are.

## Delete everything

1. **On the iPhone and Watch.** Use [Reset Trackex](#reset-trackex).
2. **On the hub.** Delete the hub's data directory to remove its history and certificate. For pipx, run `trackex-hub setup --uninstall --delete-data`. See [uninstall](../hub/maintenance.md#uninstall).
3. **Backups.** Copies you made with `trackex-hub backup` hold your history. Delete them too. Older backups of the iPhone, in iCloud or on a computer, also still hold what was on the phone ([data and retention](../architecture/data-and-retention.md#in-backups-of-your-iphone)).

## If it does not work

See [troubleshooting.md](troubleshooting.md#import-export-and-deletion).
