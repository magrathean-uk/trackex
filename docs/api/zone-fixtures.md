# Shared zone filter fixtures

`fixtures/geometry/valid/zone-filter--cases.json` holds synthetic phone tracks past a zone and what the phone stores of each. The expected points were computed by hand from the rules in [hub-v1.md](hub-v1.md). They are the reference. No test helper is.

| Test | What it checks |
| --- | --- |
| `Tests/TrackexCoreTests/Zones/SharedZoneFilterTests.swift` | The phone's `ZoneFilter`, from a fresh state to `finish`, turns `raw` into `stored` |
| `hub/tests/zone_fixtures.rs` | The hub keeps the points and flags of `stored` through ingest and a rebuild of the day, and draws `lines` lines that stay out of the zone and do not join across a break |

The hub does not filter zones, so its test reads `stored` and not `raw`.

## Format

`docs/api/schemas/zone-filter.schema.json` states the fields, types and ranges, and `tools/contract/check.py` checks the file against it. `fixtures/geometry/invalid/zone-filter--missing-break.json` lacks one stored `break_before` and must fail. The schema is for this test data only and is not part of the wire contract.

- `start_ms` is the UTC time of each track's start, in milliseconds since 1970. `ms` counts from it.
- `centre` is the centre of every zone. `radii_m` gives one circle for each radius.
- Every position is `east_m` metres due east of the centre (negative is west), at the latitude of the centre. The longitude is the centre's plus `east_m / (R * cos(latitude))` radians, with `R` = 6,371,008.8 m.
- `point` holds the readings every point has. The source is `phone` and there is no event. Rim points copy them.
- `break_before` in `raw` is false when left out.
- `lines` counts the lines of one day at each of levels 0 to 3.

Positions compare within 0.01 m, because the phone moves a rim point by millimetres to keep it outside the zone.

## Cases

| Case | Point of it |
| --- | --- |
| duplicate circles | The same circle twice gives one pair of rim points. The hidden fix is anchored at the centre, so the way out is timed from there: 46,667 ms, not the 43,333 ms that timing from the fix itself would give |
| broken incoming edge | Neither a `break_before` nor a gap over 600 s has a raw edge, so there are no rim points |
| shared timestamps | Both rim points of a 2 ms edge round to 1 ms. The second is left out and its break passes to the next point |

## Constructed tracks

`synthetic_zone_cut` in `hub/tests/support/synth.rs` makes input for the constructed track tests in `hub/tests/zone_breaks.rs` and for the benchmark generator. It approximates the phone filter and is not a reference: it takes no account of accuracy, for one. Take expected values for a phone rule from the fixture, and add a case there when a rule needs one.
