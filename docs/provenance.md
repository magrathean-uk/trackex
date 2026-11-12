# Provenance

Trackex is AGPL-3.0-only. Donors come from the PLAN-v1 evidence; `NOTICE` is the machine-read list.

| Donor | Licence | Use |
|---|---|---|
| teslatlas-service, unsaid, Codexex, Termex, infra | AGPL-3.0-only (own code) | copied or used as a pattern |
| CodyBontecou/whereday | AGPL-3.0-only | copied |
| pka/owntrack-rs | AGPL-3.0-only | copied into the hub |
| lenilsonjr/pulso | MIT | copied |
| sobri909/LocoKit2 | MPL-2.0 | selected files copied; each stays MPL-2.0 |
| traccar/traccar-client-ios, aaronpk/Overland-iOS | Apache-2.0 | copied |
| groue/GRDB.swift, vincentneo/CoreGPX, ts95/WatchConnectivitySwift | MIT | dependencies |
| georust/geo, georust/gpx, georust/geojson | MIT OR Apache-2.0 | dependencies |

Not reusable: the Dawarich iOS app, tess1o/geopulse, mixpeek/amux, LocoKit version 1.

## Rules

- A copied file starts with a header line `Source: <donor> ...` where `<donor>` is a name in `NOTICE`.
- A file from an MPL-2.0 donor also keeps the MPL header (`This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0`).
- Run `python3 tools/provenance/check.py [root]`; it exits non-zero on an unlisted donor or a missing MPL header. A new donor is added to `NOTICE` (and the licence text to `LICENSES/` if new) by the task that copies it.
