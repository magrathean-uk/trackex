# Map smoothness bench (M10, part 1 of 2)

Opt-in replay of one pan and zoom script over a synthetic 1,000,000-point history (1,000 days, open ocean, no
real coordinates; 74,334 coarsest-level vertices), through `MapOverlayDriver`, both renderers and `MapModel`,
with a stand-in for MapKit that draws each visible 256 pt tile that is new or invalidated (2 px per point) and
settles loads between steps. Run: `TRACKEX_MAP_SMOOTH=1 swift test -c release -Xswiftc -enable-testing --filter
MapSmoothBenchTests` (suite `Tests/TrackexBenchTests/MapSmoothBenchTests.swift`). In Instruments the same
intervals show as signposts: subsystem `uk.magrathean.trackex`, category `Map`: `tileDraw`, `localDraw`,
`tileLoad`, `mainPrep`.

Script: city zoom (MapKit z13), 12 pans of 120 pt with a pending point every 4th, zoom out to z10, in to z14,
6 pans back, 5 taps. Phase "tiles" is tile mode; phase "local" the same history with tiles held back (an
unconfirmed deletion), drawn from the coarsest level. Apple M3 Pro, shared machine, macOS CoreGraphics: it
ranks changes; a phone run settles absolute numbers. "Blank" counts tile draws with no ink where a tile with
routes exists at that zoom (mostly first sight of a tile not loaded yet).

| phase | build | tile draws | tile draw ms | local draws | local draw ms | main-actor prep ms | full repaints | rect repaints | load calls | blank |
|---|---|---|---|---|---|---|---|---|---|---|
| tiles | before (2 runs) | 226 | 8,172-8,212 | 170 | 1 | 0-1 | 8 | 147-154 | 226 | 23 |
| tiles | after M2-M4 | 209 | 7,424 | 138 | 1 | 1 | 2 | 85 | 138 | 28 |
| local | before (2 runs) | - | - | 181 | 202-204 | 9-10 | 8 | 0 | - | - |
| local | after M2-M4 | - | - | 145 | 186 | 2 | 2 | 3 | - | - |

The after build also prefetches one level each way (321 keys loaded against 147-154). Draw time per tile is
unchanged by design (the look and the stroking stay; M5 and M8 take that on); what fell is the number of
repaints and the main-actor share.

## Part 2: look and cost (M1, M5, M7, M8)

Same replay, same machine class, 9 Dec 2026, release build. "Before" is the base of part 2 (5f7ce2a, part 1's
after); "after" is feat/map-smooth-2. Strokes count every `strokePath` of both route renderers. The sweep runs the
tile phase again on fresh tiles for each most-segments-per-path value (`TRACKEX_MAP_SMOOTH_BATCHES=8,64,512,0`,
0 being one path per stroke and visit bucket). Draw counts differ between rows because cheaper draws let the
stand-in draw more often between settles; compare time per draw.

| phase | build | tile draws | tile draw ms | ms per draw | strokes | local draws | local draw ms | blank |
|---|---|---|---|---|---|---|---|---|
| tiles | before (batches of 8, halo always, additive) | 209 | 7,073 | 33.8 | about 80,000 (not counted) | 138 | 1 | 28 |
| tiles | after, batches of 8 | 207 | 4,452 | 21.5 | 79,608 | 138 | 2 | 28 |
| tiles | after, batches of 64 | 232 | 1,656 | 7.1 | 12,291 | 138 | 2 | 32 |
| tiles | after, batches of 512 (chosen) | 261 | 1,149 | 4.4 | 3,913 | 138 | 3 | 39 |
| tiles | after, one path per stroke | 259 | 1,474 | 5.7 | 2,923 | 138 | 2 | 36 |
| local | before (tiles held: whole coarsest history stroked) | - | - | - | - | 145 | 174 | - |
| local | after (tiles held: today and pending only, M1) | - | - | - | 6 | 145 | 1 | - |

Findings. Batches of 8 existed because stacked repeats in one path cost seconds on the 20M bench; with repeats
merged into weights (payload v2, and the stand-in merges as the hub does) a path holds few stacked segments, and
512 segments a path is the cheapest: 4.4 ms a draw against 33.8 before, strokes down about 20 times. One path per
stroke is close but slower (a long path's scanline edge list grows), so `RouteTileGeometry.defaultSegmentsPerPath`
is 512, which still bounds a pile of unmerged repeats from an older hub. The "after, batches of 8" row isolates
the rest: no halo pass at overview (M7), four visit buckets instead of three visits, normal blending: 4,452 ms
against 7,073. The local row is M1: with tiles held back above the local budget nothing of the history is stroked
locally any more. Blank first-sight draws rise with the draw count (more draws before the first load lands), not
per draw. Phone numbers still to be confirmed on a device.
