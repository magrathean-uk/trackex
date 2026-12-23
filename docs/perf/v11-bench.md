# v1.1 map-at-scale benchmark (V11-BENCH)

Measurement only; no product behaviour changed. Synthetic data throughout (local metres around an open-ocean origin; no real coordinates, and none in this file). Machine: Apple M3 Pro, macOS 27.2, release builds, run on a shared, loaded Mac, so absolute times are indicative (fastest of 3 hub reads, fastest of 2 phone runs).

## What was measured

- **Generator** (`hub/examples/v11_bench/generator.rs`): fixed seed; walks and drives with noise and gaps, a Saturday watch hike, three zones (applied with the phone's own zone filter) and three deleted areas (removed through `POST /v1/points/delete-area`). History length is 100 days per 100k points, so 1M is about 2.7 years of dense tracking and 5M about 10 years. Two variants: **commute** (a repeated commute and a few outings, which the hub merges into few lines) and **wide** (every day drives somewhere new: the hard case for line count). 5M was run for commute only.
- **Hub** (`scripts/bench-v11-hub.sh`, `cargo run --features bench --example v11_bench`, not in `cargo test`): ingest through the real `POST /v1/ingest/overland` path, then `GET /v1/tracks?period=all&level=L` following every cursor page, at each level the phone asks for (3 coarsest to 0 finest), loopback HTTP. Server time is wall time from request to last byte, summed over pages. RSS is the whole benchmark process (hub, client and generator), sampled with `ps` every 50 ms. Level 3 is read cold once (builds the cached geometry of every day), then warm.
- **Phone** (`scripts/bench-v11-phone.sh`, test target `TrackexBenchTests`, opt-in by `TRACKEX_V11_DIR`, skipped by `scripts/swift-test.sh`): decodes the dumped hub pages with `HubWire.tracksPage`, loads them into `MapModel`, builds the draw input (projection, vertex skipping, `GlowRenderCore.path`) for the whole history and for a 5 km city view, then one CoreGraphics bitmap draw of a 1170 x 2532 viewport. Memory is `phys_footprint` from mach `task_info` above the process baseline. One process per size and level. Drawing on a device is not measured; the draw columns are macOS CoreGraphics and only a rough guide.

Thresholds: reply over about 10 MB, prep time over 1 s, memory over 300 MB.

## Results

### Hub: ingest and storage

| points sent | history | stored | ingest s | points/s | DB MiB | days | lines at all-time |
|---|---|---|---|---|---|---|---|
| 100,000 | commute | 95,949 | 3 | 31,891 | 24 | 100 | 355 |
| 500,000 | commute | 479,314 | 16 | 30,215 | 113 | 500 | 1,734 |
| 1,000,000 | commute | 959,012 | 31 | 30,932 | 225 | 1000 | 3,424 |
| 5,000,000 | commute | 4,816,769 | 139 | 34,711 | 1124 | 3650 | 14,292 |
| 100,000 | wide | 98,846 | 3 | 32,782 | 24 | 100 | 459 |
| 500,000 | wide | 494,715 | 15 | 33,648 | 115 | 500 | 2,126 |
| 1,000,000 | wide | 989,229 | 30 | 32,571 | 229 | 1000 | 4,211 |

### Hub: all-time history reply (GET /v1/tracks?period=all, every page)

| points | history | level | pages | reply MiB | vertices | server s (warm) | largest page s | peak RSS MiB |
|---|---|---|---|---|---|---|---|---|
| 100,000 | commute | 3 (cold) | 1 | 0.3 | 6,884 | 0.39 | 0.39 | 21 |
| 100,000 | commute | 3 | 1 | 0.3 | 6,884 | 0.02 | 0.02 | 21 |
| 100,000 | commute | 2 | 1 | 0.3 | 7,803 | 0.02 | 0.02 | 21 |
| 100,000 | commute | 1 | 1 | 0.4 | 9,709 | 0.02 | 0.02 | 21 |
| 100,000 | commute | 0 | 2 | 2.2 | 57,163 | 0.04 | 0.04 | 26 |
| 500,000 | commute | 3 (cold) | 1 | 1.5 | 34,534 | 1.39 | 1.39 | 43 |
| 500,000 | commute | 3 | 1 | 1.5 | 34,534 | 0.20 | 0.20 | 41 |
| 500,000 | commute | 2 | 1 | 1.6 | 39,052 | 0.18 | 0.18 | 41 |
| 500,000 | commute | 1 | 1 | 2.0 | 49,159 | 0.20 | 0.20 | 45 |
| 500,000 | commute | 0 | 6 | 10.9 | 284,100 | 0.33 | 0.06 | 43 |
| 1,000,000 | commute | 3 (cold) | 2 | 2.9 | 67,851 | 2.65 | 2.15 | 62 |
| 1,000,000 | commute | 3 | 2 | 2.9 | 67,851 | 0.58 | 0.43 | 65 |
| 1,000,000 | commute | 2 | 2 | 3.2 | 76,993 | 0.58 | 0.38 | 69 |
| 1,000,000 | commute | 1 | 2 | 4.0 | 97,179 | 0.60 | 0.32 | 69 |
| 1,000,000 | commute | 0 | 12 | 21.8 | 568,274 | 0.78 | 0.07 | 69 |
| 5,000,000 | commute | 3 (cold) | 6 | 12.5 | 298,192 | 18.42 | 5.79 | 214 |
| 5,000,000 | commute | 3 | 6 | 12.5 | 298,192 | 9.48 | 1.63 | 214 |
| 5,000,000 | commute | 2 | 7 | 13.9 | 337,150 | 9.51 | 1.43 | 214 |
| 5,000,000 | commute | 1 | 9 | 17.3 | 425,966 | 9.61 | 1.15 | 214 |
| 5,000,000 | commute | 0 | 59 | 110.1 | 2,878,947 | 10.70 | 0.20 | 215 |
| 100,000 | wide | 3 (cold) | 1 | 0.3 | 7,153 | 0.30 | 0.30 | 31 |
| 100,000 | wide | 3 | 1 | 0.3 | 7,153 | 0.01 | 0.01 | 31 |
| 100,000 | wide | 2 | 1 | 0.3 | 8,299 | 0.01 | 0.01 | 31 |
| 100,000 | wide | 1 | 1 | 0.5 | 11,386 | 0.01 | 0.01 | 31 |
| 100,000 | wide | 0 | 2 | 2.0 | 52,526 | 0.03 | 0.03 | 32 |
| 500,000 | wide | 3 (cold) | 1 | 1.5 | 34,235 | 1.78 | 1.78 | 79 |
| 500,000 | wide | 3 | 1 | 1.5 | 34,235 | 0.09 | 0.09 | 79 |
| 500,000 | wide | 2 | 1 | 1.7 | 39,471 | 0.11 | 0.11 | 80 |
| 500,000 | wide | 1 | 2 | 2.2 | 54,358 | 0.10 | 0.09 | 80 |
| 500,000 | wide | 0 | 6 | 10.1 | 261,063 | 0.21 | 0.04 | 82 |
| 1,000,000 | wide | 3 (cold) | 2 | 2.9 | 67,991 | 2.78 | 2.28 | 154 |
| 1,000,000 | wide | 3 | 2 | 2.9 | 67,991 | 0.27 | 0.20 | 160 |
| 1,000,000 | wide | 2 | 2 | 3.3 | 78,506 | 0.27 | 0.17 | 166 |
| 1,000,000 | wide | 1 | 3 | 4.4 | 108,258 | 0.29 | 0.13 | 169 |
| 1,000,000 | wide | 0 | 11 | 20.1 | 521,941 | 0.45 | 0.05 | 169 |

### Phone: decode and map draw input (macOS, release build, one process per cell)

| points | history | level | reply MiB | decode s | MapModel load s | held MiB | prep whole s | prep city s | peak MiB (decode) | draw whole s | draw 5 km s |
|---|---|---|---|---|---|---|---|---|---|---|---|
| 100,000 | commute | 0 | 2.2 | 0.044 | 0.004 | 10 | 0.002 | 0.003 | 10 | 0.03 | 0.15 |
| 100,000 | commute | 1 | 0.4 | 0.010 | 0.001 | 2 | 0.000 | 0.000 | 2 | 0.02 | 0.11 |
| 100,000 | commute | 2 | 0.3 | 0.009 | 0.001 | 2 | 0.000 | 0.000 | 2 | 0.02 | 0.11 |
| 100,000 | commute | 3 | 0.3 | 0.008 | 0.001 | 2 | 0.000 | 0.000 | 2 | 0.02 | 0.11 |
| 500,000 | commute | 0 | 10.9 | 0.218 | 0.021 | 19 | 0.010 | 0.011 | 37 | 0.15 | 0.72 |
| 500,000 | commute | 1 | 2.0 | 0.047 | 0.004 | 9 | 0.002 | 0.002 | 9 | 0.13 | 0.61 |
| 500,000 | commute | 2 | 1.6 | 0.040 | 0.003 | 8 | 0.002 | 0.002 | 8 | 0.12 | 0.62 |
| 500,000 | commute | 3 | 1.5 | 0.041 | 0.003 | 7 | 0.002 | 0.001 | 7 | 0.12 | 0.69 |
| 1,000,000 | commute | 0 | 21.8 | 0.437 | 0.043 | 21 | 0.021 | 0.022 | 73 | 0.26 | 1.47 |
| 1,000,000 | commute | 1 | 4.0 | 0.088 | 0.007 | 17 | 0.004 | 0.004 | 17 | 0.16 | 1.11 |
| 1,000,000 | commute | 2 | 3.2 | 0.079 | 0.006 | 14 | 0.004 | 0.003 | 14 | 0.17 | 1.19 |
| 1,000,000 | commute | 3 | 2.9 | 0.071 | 0.005 | 13 | 0.003 | 0.003 | 13 | 0.16 | 1.19 |
| 5,000,000 | commute | 0 | 110.1 | 2.126 | 0.196 | 99 | 0.099 | 0.166 | 351 | 1.00 | 6.58 |
| 5,000,000 | commute | 1 | 17.3 | 0.376 | 0.029 | 39 | 0.019 | 0.017 | 58 | 0.70 | 5.37 |
| 5,000,000 | commute | 2 | 13.9 | 0.312 | 0.024 | 29 | 0.015 | 0.013 | 48 | 0.68 | 5.07 |
| 5,000,000 | commute | 3 | 12.5 | 0.336 | 0.025 | 24 | 0.018 | 0.017 | 42 | 0.76 | 5.30 |
| 100,000 | wide | 0 | 2.0 | 0.041 | 0.003 | 9 | 0.002 | 0.002 | 9 | 0.04 | 0.23 |
| 100,000 | wide | 1 | 0.5 | 0.011 | 0.001 | 3 | 0.001 | 0.000 | 3 | 0.03 | 0.23 |
| 100,000 | wide | 2 | 0.3 | 0.009 | 0.001 | 2 | 0.000 | 0.000 | 2 | 0.03 | 0.24 |
| 100,000 | wide | 3 | 0.3 | 0.008 | 0.001 | 2 | 0.000 | 0.000 | 2 | 0.03 | 0.24 |
| 500,000 | wide | 0 | 10.0 | 0.197 | 0.017 | 17 | 0.010 | 0.009 | 34 | 0.17 | 1.11 |
| 500,000 | wide | 1 | 2.2 | 0.051 | 0.004 | 10 | 0.003 | 0.002 | 10 | 0.11 | 1.10 |
| 500,000 | wide | 2 | 1.7 | 0.040 | 0.003 | 8 | 0.002 | 0.002 | 8 | 0.11 | 1.05 |
| 500,000 | wide | 3 | 1.5 | 0.037 | 0.003 | 7 | 0.002 | 0.001 | 7 | 0.10 | 1.06 |
| 1,000,000 | wide | 0 | 20.1 | 0.387 | 0.035 | 16 | 0.020 | 0.018 | 66 | 0.33 | 2.10 |
| 1,000,000 | wide | 1 | 4.4 | 0.098 | 0.008 | 17 | 0.005 | 0.004 | 17 | 0.21 | 2.02 |
| 1,000,000 | wide | 2 | 3.3 | 0.077 | 0.006 | 15 | 0.004 | 0.003 | 15 | 0.20 | 2.00 |
| 1,000,000 | wide | 3 | 2.9 | 0.070 | 0.005 | 13 | 0.003 | 0.003 | 13 | 0.20 | 2.01 |

Notes on the columns: "held MiB" is what the loaded `MapModel` costs; "peak MiB (decode)" is the highest footprint while decoding the pages. "Prep" is the path-building step; "draw" is one CoreGraphics draw of the same input.

## Where each curve breaks

- **Reply size (all pages together):** levels 3 to 1 stay under 10 MB up to 1M points (3 to 4.4 MiB). At 5M the coarsest level is already 12.5 MiB (commute). **Level 0 breaks first**: 10 to 11 MiB at 500k, 20 to 22 MiB at 1M, 110 MiB at 5M. Each page is capped near 2 MiB, so no single response is large; the total is what grows.
- **Server time:** warm all-time reads are 0.1 to 0.6 s up to 1M, then **break at 5M** (about 9.5 s at every level, 1.6 s for the largest page; cold level 3 takes 18 s). The cost barely changes with level (level 3 and level 0 differ by about 10 percent although level 0 carries 10 times the vertices), so it is per-day or per-line work, not vertex volume; this was not profiled. Cold level 3 is already 2.6 to 2.8 s at 1M. A 304 revalidation still costs as much as building the reply (0.4 s at 1M commute, 1.7 s at 5M), because the hub builds and hashes the page to compute the tag.
- **Phone prep time:** never breaks. Path building is 0.02 s at 1M and 0.1 s at 5M (level 0, whole history). Decode is 0.4 s at 1M and 2.1 s at 5M for level 0; **decode breaks 1 s only for level 0 at 5M**. The `MapModel` load itself is under 0.2 s everywhere.
- **Phone memory:** held model is 13 to 21 MiB at 1M and 24 to 99 MiB at 5M. Decode peak at 1M is 13 to 17 MiB for levels 3 to 1 and 66 to 73 MiB for level 0; at 5M it is **351 MiB for level 0, over 300 MB**, and 42 to 58 MiB for levels 3 to 1.
- **Drawing (macOS CoreGraphics, indicative only):** the 5 km city view costs 0.6 to 1.1 s at 500k, **1.1 to 2.1 s at 1M** and 5 to 6.6 s at 5M, because the renderer still walks every line of the history. This is the first thing to break on the phone side, and the case tiles solve.
- **Hub memory:** peak 214 MiB at 5M reads, 154 to 178 MiB at 1M wide, under 80 MiB at 1M commute. Ingest runs at about 31k to 35k points/s and the SQLite file is about 225 MiB per million points (1.1 GiB at 5M). The 5M ingest and delete RSS readings (16 and 19 MiB) look wrong (sampler on a loaded host) and should be ignored.

## Recommendation for the tile work

Up to about 1M points the existing all-time reads are fine on the hub and the phone: replies are 3 to 4 MiB at levels 3 to 1, decode is under 0.1 s and the model holds under 20 MiB, so tiles are not needed for size or memory at the current scale. What breaks first as history grows is the renderer, not the data: a 5 km city view already takes over a second to draw at 1M points because every line of the history is drawn, and the 5M hub read takes 9.5 s warm. Tiles should therefore be keyed by zoom level and area (level 3 for the whole-history view, finer levels only for the viewport), so the phone requests and draws only what is on screen, and the hub should cache or precompute per-tile geometry with a cheap validator rather than rebuilding and hashing the full page for a 304 (the revalidation cost equals the build cost today). Level 0 for the whole history (22 MiB at 1M, 110 MiB at 5M, 351 MiB decode peak at 5M) should never be requested without an area. The per-day or per-line cost behind the flat 9.5 s at 5M should be profiled before the tile design fixes its granularity.

## Route tiles at 1M (V11-HUB-TILES)

`GET /v1/tiles/{z}/{x}/{y}` measured by the same harness (`tile_passes` in `hub/examples/v11_bench/main.rs`), 1M commute history, one run on the shared Mac after the tracks passes (day geometry already cached), fastest of 3 for warm and 304. The same run's tracks numbers are given for comparison next to the earlier ones.

| read | tiles | reply | cold s | warm s (stored) | 304 s |
|---|---|---|---|---|---|
| first tile read (before the fix round it took the bounds of all 1000 days: 0.12 s) | 1 | 8 B | under 0.001 | - | - |
| whole history at z7 (fits in 4 tiles) | 4 | 20 KB (largest 18 KB) | 0.039 | 0.002 | 0.002 |
| city view, 3 x 3 tiles at z13 around home | 9 | 2.6 MiB (largest 1.6 MB) | 0.57 | 0.011 | 0.006 |
| for comparison: tracks level 3, all pages (this run / earlier) | 2 pages | 2.9 MiB / 2.9 MiB | 2.43 / 2.65 | 0.56 / 0.58 | 0.42 (rebuilds the page) |
| for comparison: tracks level 0, all pages (this run / earlier) | 12 pages | 21.8 MiB / 21.8 MiB | - | 0.76 / 0.78 | - |

Reading: the whole-history view drops from 2.9 MiB to 20 KB, and a revalidation drops from 0.42 s (the full page rebuilt and hashed) to about 1 ms per tile, because the tile tag comes from the day bounds and generations alone. After the review fix round (day boxes in an R*Tree kept at write time, builds stop at the segment cap) the first read no longer takes any bounds, and the other tile numbers are unchanged. The same run's ingest took 55 s (17,461 points/s) against 31 s earlier, on a host at load 15 to 20; the new insert trigger's share of that was not isolated. The home tile at z13 hits the 200 000-segment budget (1.6 MB): a thousand days of the same commute at level 0 draw many distinct pixel segments, since GPS noise moves each day by a pixel or two. If that size matters for the phone renderer, the cheapest levers are level 1 at z13 or a lower segment budget; both are one-line changes in `hub/src/geo/tiles.rs`.

After fix round 3 (one box per day and 1/8-degree cell instead of one per day, repeats counting towards the segment cap), one rerun at 1M commute on a host at load 17 to 21: first read under 0.001 s; z7 overview 4 tiles, 20 KB, cold 0.044 s, warm 0.003 s, 304 0.003 s; z13 3 x 3 city view 2.35 MiB (largest tile 1.37 MB, down from 1.6 MB because repeats now fill the cap), cold 0.96 s, warm 0.023 s, 304 0.018 s. Ingest took 96 s (10,023 points/s). In isolation the per-cell trigger costs about 0.3 s more per 200,000 inserts than the per-day one (1.47 s against 1.19 s, in-memory SQLite on one core), so most of the slower ingest and the slower cold and warm city reads are the host load; a quiet-host rerun would settle it.

## Reproduce

From the repository root, with no other build running and with `CLEAN_DEV_BUILDS` set: `scripts/bench-v11-hub.sh 100000,500000,1000000` (add `TRACKEX_BENCH_VARIETY=wide` for the wide history; `5000000` for 5M), then `scripts/bench-v11-phone.sh 100000,500000,1000000` (`100000-wide,...` for the wide dumps). Raw results and reply dumps (synthetic coordinates, never commit) are under `$CLEAN_DEV_BUILDS/trackex/bench/v11`.

## 20M synthetic run (B3, 25 Nov 2026)

One run at 20M commute (`TRACKEX_BENCH_REPS=1 scripts/bench-v11-hub.sh 20000000`, then `TRACKEX_BENCH_LEVELS=3 scripts/bench-v11-phone.sh 20000000`) on the B3 branch: tiles thinned by weight to 65,536 segments, days read in spread order, payload v2 with speed bin and weight. Host load 20 to 70 throughout, so times are upper bounds. 3650 days, 19.56M points stored, SQLite 4.4 GiB.

| measure | 20M |
|---|---|
| ingest | 2053 s (9.5k points/s, loaded host) |
| tracks level 3 (all pages) | 21.8 MiB, 11 pages, cold 53 s, warm 20 s, 304 1.9 s |
| tracks levels 2, 1, 0 | 25.2, 33.5, 466 MiB; warm 21, 20, 26 s |
| phone, level 3 decode / model held / peak | 0.71 s / 22 MiB / 73 MiB |
| hub peak RSS (process with client and dumps) | 770 MiB |
| tiles overview z7 (4) | 0.14 MiB, largest 137 KB (9,533 segments), cold 0.87 s, warm 0.017 s, 304 0.016 s |
| tiles city z13 3 x 3 | 6.6 MiB, largest 811 KB (65,536 segments, saturated), cold 11.7 s (1.3 s a tile), warm 0.11 s, 304 0.08 s |
| tile street z16 (1) | 0.76 MiB (65,536 segments, 99.96 percent weight 1), cold 1.2 s |
| tile day lists | every city tile lists days back to 2016 (first day 2016-01-04; earliest listed 2016-01-05 to 2016-10-25), newest 2025-12-31 |
| phone tile draw, whole tile at 1024 px, Mac | overview max 28 ms; city max 299 ms, mean 178 ms; street 323 ms; decoded tiles held 10 MiB, peak 16 MiB |

Findings:
- Drawing: one stroke call per band held a thousand days of one commute; Quartz then keeps every overlapping outline edge live per scanline, and a z16 tile took 534 s, a z13 tile 96 s. Strokes in batches of 8 segments bring that to 0.3 s for a whole saturated tile (MapKit draws a quarter of it per 256-point draw tile). The cost is now about linear in segments; the next lever is a lower `MAX_SEGMENTS_PER_TILE`.
- Thinning: the z16 tile is nearly all weight 1 (GPS noise), so the first tie-break (newest day) thinned it by age (earliest day kept 2018-04). Equal weights now break by a fixed hash of the segment.
- Not met: the level-3 tracks reply is 21.8 MiB (gate: under 10 MB) and takes 20 s warm on the hub (the flat per-day cost seen at 5M). Tile mode still reads level 3 for the fit, tap fallback and the saved copy.
- Tile builds at z13 take about 1.3 s each cold; every ingest clears the tiles today's boxes touch, so the home tiles are rebuilt after each upload.

## 20M rerun after B3b (25 Nov 2026)

Same history and harness, after the B3b changes: `MAX_SEGMENTS_PER_TILE` 16,384 (was 65,536; thinning unchanged), and tile mode reading `GET /v1/tiles/summary` plus today's tracks instead of the whole-history level 3. Run: `TRACKEX_BENCH_REPS=1 TRACKEX_BENCH_TRACKS_LEVELS=3 scripts/bench-v11-hub.sh 20000000`, then `TRACKEX_BENCH_LEVELS=3 scripts/bench-v11-phone.sh 20000000`. Host load 40 to 57 throughout (other jobs in the slots), so every time is an upper bound. 3650 days, 19.56M points stored, SQLite 4.3 GiB.

| measure | B3 (65,536 cap, level 3 read) | B3b |
|---|---|---|
| what tile mode reads on a reload | tracks level 3: 21.8 MiB, 11 pages, warm 20 s (34 s this run), 304 1.9 s | summary 47.6 KB (first 0.63 s, warm 0.28 s, 304 0.28 s) plus today at level 3, 7.4 KB, 0.005 s |
| tiles overview z7 (4) | 0.14 MiB, largest 9,533 segments | unchanged (below the cap): 0.14 MiB, cold 2.7 s, warm 0.016 s |
| tiles city z13 3 x 3 | 6.6 MiB, largest 811 KB (65,536 segments) | 1.78 MiB, largest 216 KB (16,384 segments); cold 15.6 s (1.7 s a tile), warm 0.13 s, 304 0.13 s |
| tile street z16 (1) | 0.76 MiB (65,536 segments) | 0.20 MiB (16,384 segments), cold 1.3 s |
| phone tile draw, whole tile at 1024 px, Mac | city max 299 ms, mean 178 ms; street 323 ms | **city max 102 ms, mean 52 ms**; street 126 ms; overview max 32 ms |
| phone decoded tiles held / peak | 10 / 16 MiB | 3 / 6.6 MiB |
| phone, level 3 decode peak / model held (no longer read in tile mode) | 73 / 22 MiB | same (still the path for a hub without the summary) |

Findings:
- The dense-tile target holds on the Mac: the slowest city tile draws in about 100 ms whole, and MapKit draws a quarter of it per 256-point call. A device run is still needed to settle it.
- The level-3 gate (under 10 MB) is met by not reading level 3 in tile mode: a reload costs one 48 KB summary (a 304 when nothing changed) and today's few KB. The summary's 0.28 s is building and hashing the 3650-day body on a loaded host; it reads indexes only. The level-3 reply itself is unchanged (21.8 MiB) and is now read only from a hub without the summary or with tiles off. Since December 2026 today is read at the level of the zoom, not at level 3, so its reply is larger when zoomed in; that size has not been measured.
- Day lists: a segment carries the newest day that drew it, so a heavily used segment is stamped with a recent day whatever its age. The earliest listed day per city tile is 2016-01 to 2016-07 in seven tiles, 2018-02 and 2019-06 in the two most-travelled ones (was 2016 in every tile at 65,536). Old routes are still drawn; only the day stamp moves forward. Overview tiles list days back to 2016-01-05.
- The hub harness check `oldest_day_kept` (the oldest touching day listed exactly) is 0 in every set. Inferred, not measured: it was 0 at 65,536 too, since that run listed 2016-01-05 at the earliest against a first day of 2016-01-04; the oldest day's segments are almost all redrawn by later days.

## 20M rerun after the B3 review fixes (25 Nov 2026)

Same history and harness after the final B3 round: migration 0008 (trigger-kept summary counters), the summary's days as a bitmap and its box from the R*Tree root node, tracks reads that build at most 100,000 points of cold days per request (partial and `no-store` past it), and tile thinning that keeps each day's best segment. The harness now warms every day after the cold level-3 read, since that read no longer builds the history. Run: `TRACKEX_BENCH_REPS=1 TRACKEX_BENCH_TRACKS_LEVELS=3 scripts/bench-v11-hub.sh 20000000`. Shared host (other slots busy), so times are upper bounds.

| measure | B3b | B3 review fixes |
|---|---|---|
| ingest | 2326 s (8.4k points/s) | 2511 s (7.8k points/s; includes one counter update per point) |
| summary body / first / warm / 304 | 47.6 KB / 0.63 s / 0.28 s / 0.28 s (body built and hashed for the 304) | **908 B** / 0.29 s / 0.29 s / **under 1 ms** (one row read) |
| tracks level 3, first read of the cold history | 21.8 MiB, 11 pages, 95 s, every day built under the store lock | 6.3 MiB, 4 pages, 940 of 3650 days, 24.5 s, partial (`no-store`); the rest left to the warmer |
| warming every day (the warmer's work, in one go) | inside the read above | 22.4 s |
| tracks level 3, warm | 21.8 MiB, 34 s | 21.8 MiB, 25 s |
| tiles city z13 3 x 3 | 1.78 MiB, largest 16,384 segments, at most 1947 days listed, cold 15.6 s | 1.83 MiB, largest 16,384 segments, at most **3081 days** listed, cold 17.5 s, warm 0.18 s |
| tiles overview z7 / street z16 | unchanged | unchanged (0.14 MiB; 0.20 MiB at 16,384 segments) |

Findings:
- The summary is now flat in the history: a 304 reads the one counter row; a 200 scans the day index once (0.29 s at 3650 days on the loaded host) and one R*Tree node, and its days cost one bit each (908 bytes here; at most about 0.6 MB at the widest span the store can hold, capped at 1 MiB).
- No read builds an unbounded cold history: the first level-3 read returned 940 days within its point budget per page and marked itself partial; one page still took 19.8 s on the loaded host (its budgeted builds plus skipping cold days). A phone in tile mode never makes this read.
- Thinning now keeps each day's best segment, so a city tile lists up to 3081 days (was 1947) and the oldest touching day is kept in 1 of 9 city tiles (was 0).
