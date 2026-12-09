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
