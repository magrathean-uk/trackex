# App Store screenshots

The screenshots are native simulator captures of the sample data a customer reaches with "Try with Sample Data" on Welcome (`docs/appstore/review-notes.md`). Nothing is seeded: a UI test taps that button on a fresh simulator and walks the screens. The originals are kept untouched with a receipt; framed copies with a caption are made from them. The set for 2027.1.0 (the native iOS 27 design, branch `design-ios27`) is committed under `docs/appstore/screenshots/` for the release step to upload (G, 16 Dec 2026); earlier sets and every original stay out of git.

**To be taken again.** The iPhone pictures are from 18 December 2026 and show build 7, which was withdrawn. In build 8, the one that was released, Days folds the year and the records into **This year and records**, and Settings names the hub section of the sample data **Leave Sample Data**, so `appstore-03-days` and `appstore-06-settings` show screens that a customer does not find. They were captured again on 24 December 2026 but not framed, because Apple Frames was not installed, so the committed set is unchanged. The Watch picture was taken again that day. `scripts/check-appstore-readiness.sh` compares the commit each picture was taken from with later changes to the screens and prints a `GAP:` line.

The README shows three pictures from `docs/assets`, without a frame or caption. The Map and Days pictures are originals of that run, scaled to 414 pixels wide. The Watch picture does not come from the iPhone export: it was captured on its own with the debug tracking flags, as the honesty notes below explain.

## Scenes

Order is the storefront order; the map comes first.

| # | File stem | Screen | Caption (en-GB) |
|---|---|---|---|
| 1 | `appstore-01-map` | Map tab, all-time map in speed colours | All-time map / Coloured by speed |
| 2 | `appstore-02-map-area` | The same map with downtown dragged to the middle, then two double taps (Willow Glen to Japantown) | Street to country / Routes stay drawn at every zoom |
| 3 | `appstore-03-days` | Days tab, newest first | Days / Distance and time for each day |
| 4 | `appstore-04-day` | The second newest day (walk, run and bike) | One day / Route and speed |
| 5 | `appstore-05-day-details` | Day details: readings and speed chart | Day details / Distance, time and a speed chart |
| 6 | `appstore-06-settings` | Settings while sample data is on | No account / History goes to your own hub |
| 7 | `appstore-07-welcome` | Welcome, first run (taken before the sample is entered) | Sample data / Try it without a hub |
| W1 | `appstore-watch-01-status` | Watch status screen in a synthetic tracking state (debug-only launch flag `-trackex-design-watch-tracking`) | none (unframed) |

Captions live in `tools/appstore/copy.json`; change them there. The seven iPhone scenes are also listed in `tools/appstore/stage_screenshots.py`; a new or renamed scene changes both. Review pictures are named `appstore-review-*` and are never framed, so they need no caption.

## Sizes

Checked against Apple's [screenshot specifications](https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications/) on 29 November 2026.

| Set | Size | Apple slot |
|---|---|---|
| `framed/iphone-6.9/` | 1320 x 2868 | iPhone with Dynamic Island, large display (iPhone 17 Pro Max) |
| `framed/iphone-6.3/` | 1206 x 2622 | iPhone with Dynamic Island, medium display (iPhone 17 Pro); the slot Apple requires |
| `originals/iphone/` | 1320 x 2868 | raw captures from the iPhone 17 Pro Max simulator |
| `originals/watch/` | 422 x 514 | Apple Watch Ultra 3 and Ultra 4; upload these as they are |

The 6.3-inch set is the 6.9-inch framed picture scaled down (the two aspect ratios differ by 0.07 %). Watch screenshots are not framed: App Store Connect accepts only the watch's own screen size. `complications/` holds the complication views rendered by the app on a dark stand-in; they are design references, not a store size.

## Re-running

The capture is heavy: run no other build beside it. It builds, creates its own simulators and deletes them at the end. `SHOTS` is a folder of your choice outside the repository.

```sh
tools/appstore/export-screenshots.sh "$SHOTS"        # iphone, watch or all (default)
tools/appstore/frame-screenshots.sh "$SHOTS"
```

- `export-screenshots.sh` builds the app and UI tests under `$CLEAN_DEV_BUILDS/trackex`, creates an iPhone 17 Pro Max simulator, sets the 9:41 status bar, runs only `TrackexAppStoreScreenshotTests` (`AppUITests/AppStoreScreenshotTests.swift`) with `TRACKEX_APPSTORE_SHOTS=1` and exports its `appstore-*` attachments from the result bundle. For the Watch it builds the Watch app, creates an Apple Watch Ultra simulator and runs `tools/e2e/watch-shots.sh` on it; watchOS refuses the status bar override, so the watch shows the real time. The load gate and warm-up follow `tools/e2e/ui-test.sh`.
- Without `TRACKEX_APPSTORE_SHOTS=1` the test skips, so the normal UI suite is unchanged.
- An export needs all seven store scenes, once each, at 1320 x 2868; a Watch run needs the status picture at 422 x 514 and the four complications. Any other iPhone capture must be an `appstore-review-*` one.
- Framing needs the original and the caption of all seven store scenes, and frames only those.
- `frame-screenshots.sh` runs `asc-screens --kind iphone-latest --template title-top` once per scene (it takes one caption per locale per run), on a gradient from `surfaceBase` through `surfaceControl` to the amber accent (`#08090B,#1C1F23,#FFA845`), then `asc-screens --check` and `stage_screenshots.py`'s size and alpha check of both sets.
- Look at every picture before using it. Nothing uploads: sending them to App Store Connect needs G's yes.

## Where the pictures live

Committed, for 2027.1.0 (`docs/appstore/screenshots/`):

```
iphone-6.9/appstore-0N-<scene>.png   1320 x 2868, framed, captions from tools/appstore/copy.json
watch/appstore-watch-01-status.png   422 x 514, unframed, alpha removed
manifest.json                        framed picture to original, by SHA-256
receipts.json                        originals: size, SHA-256, build, commit, simulator
```

`asc-screens --check docs/appstore/screenshots/iphone-6.9` validates the iPhone set. asc-screens has no Watch kind, so the Watch picture is checked by size and by having no alpha channel. The 6.3-inch copies are not committed: App Store Connect scales the 6.9-inch set. These were captured with the review extras on (`TRACKEX_APPSTORE_EXTRA=1`, `TRACKEX_APPSTORE_DARK=1`), whose `appstore-review-*` pictures are design review material, not store scenes.

Working copies, outside git, in `$SHOTS`:

```
originals/iphone/appstore-0N-<scene>.png
originals/watch/appstore-watch-01-status.png
complications/design-complication-<family>.png
framed/iphone-6.9/<scene>.png
framed/iphone-6.3/<scene>.png
framed/manifest.json
copy.json
receipts.json
sample-routes.txt
```

## Receipts

`receipts.json` (written by `tools/appstore/receipts.py`) holds one entry per original:

```json
{
  "format": 1,
  "screenshots": [
    {
      "file": "/abs/path/originals/iphone/appstore-01-map.png",
      "kind": "iphone",
      "scene": "appstore-01-map",
      "width": 1320, "height": 2868, "bytes": 1234567,
      "sha256": "...",
      "exported_at": "2026-11-29T14:00:00Z",
      "build": "1.0 (18), Debug",
      "commit": "e8a4539",
      "simulator": {"device": "iPhone 17 Pro Max", "runtime": "iOS-27-2"},
      "source": "simulator capture of the sample data reached through Try with Sample Data"
    }
  ]
}
```

A commit ending in `+changes` means the app, sources or UI tests had uncommitted changes at capture time. `framed/manifest.json` links each framed picture to its original by SHA-256.

## Honesty notes

- Simulator captures of a Debug build, not a physical device. The UI is the real app; the 9:41 status bar is a simulator override.
- The history is the fictional sample (`DemoHistory`): two weeks of made-up trips between public places around downtown San Jose (Apple's default simulator area): two walks, a run on the Guadalupe River Trail, a bike commute, a ride on the Los Gatos Creek Trail, two town drives and a drive out on I-280. It is not the owner's location and holds no recorded data.
- The trips follow real streets. On entry the app routes them with Apple Maps (`MapKitDemoRouteResolver`, in memory only, at most 8 s); any trip that cannot be routed keeps its built-in line, baked from OpenStreetMap by `tools/appstore/demo-routes.py` (ODbL, see `NOTICE`). The capture waits 12 s after entering sample data so the Apple Maps lines are drawn, and `export-screenshots.sh` writes the app's log line naming the trips Apple Maps routed to `sample-routes.txt`.
- Settings no longer shows the red stop badge in sample data (fixed in `App/iOS/Shell/RootView.swift`): a fresh phone has no Location permission, but sample data records nothing and its tracking card shows the sample, not a stop.
- The "Sample data" label stays visible on the map, Days and Day screens, as customers see it.
- The iPhone follows the device appearance; the store set is light. The map, a Day and the speed chart are dark in both appearances.
- Speeds and distances follow the en-GB locale (miles and mph).
- The committed Watch picture shows "Tracking", "Phone left behind" and the **Stop** button. That state is synthetic: the Debug-only `-trackex-design-watch-tracking` draws it, with `-trackex-skip-permission-prompts` so no permission prompt covers it. The Watch app was not tracking, the watch simulator is not paired with a phone, and a real tracking state needs Location and Motion permissions that this run does not grant. On 24 December 2026 it was taken with those two flags by the steps of `tools/e2e/watch-shots.sh`, run by hand because another simulator was booted. It is the only Watch scene; the complication renders are not a store size.
- A failed run leaves the previous pictures and receipts of that device kind in place. The new files are staged in `$SHOTS/.stage.*`, checked, and only then renamed over the old ones. In an `all` run the iPhone set is already replaced when the Watch capture starts, so check `receipts.json` (`exported_at`, `commit`) before framing. A killed process or a power cut during the renames can leave a mixed set; the old files are then in `$SHOTS/.stage.*/old`.
- A new export does not reframe: `framed/` keeps the previous pictures until `frame-screenshots.sh` succeeds, and `framed/manifest.json` names the SHA-256 of the originals they were made from.
