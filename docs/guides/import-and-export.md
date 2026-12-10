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
   | Skipped (unusable or inaccurate) | Points too poor to use |

4. Choose **Import**, or **Cancel** (nothing is imported). While it runs, you can use the app. If Trackex is closed, it carries on from where it stopped next time. **Cancel Import** stops it after the current route and keeps what is already imported.
5. Later, **Import Health Routes Now** checks again. With **Turn On**, new workout routes are then added automatically in the background as Health records them.

If no routes appear, check iPhone Settings > Health > Data Access & Devices > Trackex.

## Import GPX files

1. Open **Settings > Import GPX**.
2. Under **Files**, choose **Choose GPX Files** and pick one or more `.gpx` files. A file can be up to 25 MB, and the files you preview together up to 50 MB. A bigger file is refused with a message to split it, and a file that would take the set past 50 MB is left out; choose fewer files at a time.
3. Trackex shows **Preview: <file name>** with **Tracks** and the same lines as above. Nothing is imported until you confirm.
4. Choose **Import**.

Importing the same file twice adds nothing. If Trackex closes during an import, choose the same files again to finish it.

## Undo an import

**Recent imports**, on the same screen, lists each run. Choose **Undo Import** on one. Trackex asks **Undo <name>?** and says it removes the points that import added, from this iPhone and from the hub. It removes only those points. The hub removes them when Trackex next reaches it, and the row says **Pending** until then.

## Export a day as GPX

1. Open the day on the Map or in Days, then the **Day details** button, then **Export GPX**. Or open **Settings > Export GPX**, choose the day, and the details open for you.
2. Choose where to save or share the file.

The file is GPX 1.1. It leaves out points inside your zones and in areas you have deleted. If it cannot make a file, it says **No GPX file could be made for this day**.

## Delete a day

1. Open the day, then **Day details**, then **Delete This Day**. Or open **Settings > Delete a day** and choose the day.
2. Confirm **Delete this day?** (**Delete**). Every point of the day is removed from this phone and from the hub.

The phone removes the day at once and queues the deletion for the hub, which applies queued deletions in order. Until it confirms, the day shows **Deletion pending on hub**, and **Settings > Upload details** counts it under **Pending deletions**. Then it shows **Deleted on the hub**. If the hub is away, the deletion waits. If the hub refuses, the day says so and it is still on the hub; **Upload details** shows it under **Not sent**.

## Delete an area

Save a zone over the place and choose **Remove** when Trackex asks **Remove points inside this zone?** ([zones-and-privacy.md](zones-and-privacy.md#points-you-have-already-recorded)). That deletes every point inside the circle, from the phone and the hub. You can delete the zone afterwards if you do not want to keep hiding that place.

## Delete everything

There is no single button for it, because your history lives on the hub, not with us. To erase it all:

1. **On the hub.** Delete the hub's data. It deletes your history and the certificate your phones pin; take a backup first if you want one ([maintenance.md](../hub/maintenance.md#uninstall)). For pipx: `trackex-hub setup --uninstall --delete-data`.
2. **On the phone.** Delete your zones in **Settings > Zones** first, if you want them gone from the iCloud Keychain copy, then delete the Trackex app. That removes the points the app stored on the iPhone.
3. **Backups.** Copies you made with `trackex-hub backup` hold your history. Delete them too.

Health data is not changed by any of this.

## If it does not work

See [troubleshooting.md](troubleshooting.md#import-export-and-deletion).
