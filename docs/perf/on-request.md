# Checks that run on request

These measurements and pictures are switched off unless the variable in the table is set. Neither `scripts/swift-test.sh` nor `scripts/gate.sh` turns them on, so run the one that covers what you changed: nothing else shows that it still works. All of them use synthetic data. Run them on a Mac from the repository root, one at a time, with `CLEAN_DEV_BUILDS` set. `<folder>` is a folder outside the checkout.

| Check | Run it after a change to | Command |
| --- | --- | --- |
| Map benchmark at scale | the map's data path or the hub's track replies | `scripts/bench-v11-hub.sh`, then `scripts/bench-v11-phone.sh` ([results](v11-bench.md)) |
| Map smoothness | map drawing or tile loading | `TRACKEX_MAP_SMOOTH=1 swift test -c release -Xswiftc -enable-testing --filter MapSmoothBenchTests` ([results](map-smooth-bench.md)) |
| Pictures of the sample city | the look of the routes | `TRACKEX_MAP_PICTURES=<folder> scripts/swift-test.sh TrackexBenchTests --filter MapPictureTests` |
| A large history at every zoom, with the slowest tile | the route renderer | `TRACKEX_MAP_SHOTS=<folder> scripts/swift-test.sh TrackexUITests --filter MapZoomRenderTests` |
| Migration of a store with 1 and 5 million points | the phone store's migrations | `TRACKEX_MIGRATION_BENCH=1 scripts/swift-test.sh TrackexStoreTests --filter largeStoreMigrationTiming` |
| Every main screen in light, dark and the largest text, with an accessibility audit | the design kit or a screen's layout | `TEST_RUNNER_TRACKEX_MAGRA_SHOTS=1 TRACKEX_UI_TIMEOUT=3600 TRACKEX_UI_SHOTS=<folder> tools/e2e/ui-test.sh` |

The last one needs a simulator and runs the whole UI suite.
