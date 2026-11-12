# Overland ingest fixtures

`valid/` files must be accepted by `POST /v1/ingest/overland` and `invalid/` files rejected with nothing stored (docs/api/hub-v1.md, interface 2). Names follow `overland-batch--<case>.json`.

`valid/overland-batch--overland-ios-sample.json` is written in the payload shape the Overland iOS app documents in its README (`locations` of GeoJSON Features with `timestamp`, `altitude`, `speed`, `horizontal_accuracy`, `vertical_accuracy`, `motion`, `battery_state`, `device_id`, `wifi` and the other app properties, plus a top-level `current`). It is a stand-in, not a capture from a device, and its coordinates are synthetic (DEC-008). M02-T08 replaces it with a real Overland iOS capture (coordinates moved to the synthetic area) under the same case name.
