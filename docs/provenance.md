# Provenance

Trackex is AGPL-3.0-only, copyright Magrathean UK Ltd. `NOTICE` is the machine-read list of donors whose code was copied in.

## Donors with copied code

| Donor | Licence | What came from it |
|---|---|---|
| teslatlas-service | AGPL-3.0-only (own code) | design system (`Sources/TrackexUI/DesignSystem/`), map view (`GlowMapView.swift`), hub client transport and Keychain (`Sources/TrackexHubClient/Client/`), the third-party legal generator |
| tesatlas-compute | Apache-2.0 (own code) | tile rasterisation, adapted into `hub/src/geo/tiles.rs` |
| Termex | AGPL-3.0-only (own code) | release script pattern (`tools/release/testflight.sh`) |

Each copied file names its donor in a `Source:` header. The three hub client files (`HubTransport.swift`, `HubDeviceCredential.swift` and `KeychainStore.swift`) also name the donor's commit at the time of the copy, so that a security fix on either side can be compared and carried over by hand.

## Vendored packages

Whole packages kept as unedited copies. All are Magrathean's own code, so they carry no `Source:` header.

| Package | Licence here | What it is |
|---|---|---|
| `Packages/magrathean-telemetry` | MIT | crash reports, on top of sentry-cocoa |
| `Packages/magrathean-stats` | MIT | anonymous usage counts, used by magrathean-telemetry |
| `magra/app/MagraUI`, `apple/` | AGPL-3.0-only, like the rest of Trackex | the magra design kit compiled into the app, and its starter, of which the app takes only `MagraConfig.swift` (`magra.lock` records the copies) |

## Removed on 25 November 2026

The PLAN-v1 donor list named more projects than were ever used. `git log -S` over every branch found no copied code and no `Source:` header for these, so they left `NOTICE`:

- Own-code patterns with no copied code: unsaid (project setup), Codexex, infra (service template; the hub unit follows the teslatlas hub unit instead).
- Third-party projects never copied: CodyBontecou/whereday, pka/owntrack-rs, lenilsonjr/pulso, sobri909/LocoKit2 (MPL-2.0), traccar/traccar-client-ios, aaronpk/Overland-iOS. The hub accepts Overland's documented JSON format; no Overland code is used.
- Listed as dependencies but never dependencies: georust/geo, georust/gpx, georust/geojson, ts95/WatchConnectivitySwift. The app uses Apple's WatchConnectivity framework.

## Dependencies

Dependencies are not donors. They are listed, with their licence texts, by `scripts/generate-third-party-legal.py`:

- App: the SwiftPM pins in `Package.resolved` (GRDB.swift, MIT) and sentry-cocoa (MIT, with parts under other licences; see `NOTICE`), which only Xcode resolves, through magrathean-telemetry, into `Sources/TrackexUI/Resources/ThirdPartyNotices.md` and `ThirdPartySBOM.json`.
- Hub: the normal dependency closure of `hub/Cargo.lock`, into `docs/legal/hub-third-party-notices.md` and `hub-third-party-sbom.json`.

`scripts/gate.sh` runs the generator with `--check`, so a dependency change without regenerated files fails the gate.

Not reusable: the Dawarich iOS app, tess1o/geopulse, mixpeek/amux, LocoKit version 1.

## Legal files in the Release archive

The unsigned iOS Release archive of `3804614d` contains three copies of the `Trackex_TrackexUI.bundle` resource bundle. Each copy matches the generated source files byte for byte.

| Enclosing product | `ThirdPartyNotices.md` | `ThirdPartySBOM.json` | Reader |
| --- | ---: | ---: | --- |
| `Trackex.app` | 28,818 bytes | 31,059 bytes | Settings > Licences opens the notices and the component inventory |
| `Watch/TrackexWatch.app` inside the app | 28,818 bytes | 31,059 bytes | No call from the Watch app |
| `PlugIns/TrackexWatchWidget.appex` inside the Watch app | 28,818 bytes | 31,059 bytes | No call from the widget |

The files total 179,631 uncompressed bytes, including 119,754 bytes in the two Watch products. The archive does not establish the download size after thinning and compression. The iPhone screens in `App/iOS/Shell/LicencesScreens.swift` use `ThirdPartyLegalDocuments` to read both files from the local module bundle. Keep all three copies until equivalent access to the notices has been established for each product.

## Rules

- A copied file starts with a header line `Source: <donor> ...` where `<donor>` is a name in `NOTICE`.
- A file from an MPL-2.0 donor also keeps the MPL header (`This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0`).
- A file may carry more than one `Source:` line. Every donor named in the first 30 lines must be in `NOTICE` with a licence.
- A file whose path `NOTICE` lists in a donor's use column must, while it exists, carry a `Source:` header naming at least one of the donors it is listed under. If any donor named in the header or listed for the path is under MPL-2.0, the MPL header is required.
- Run `python3 tools/provenance/check.py [root]`; it exits non-zero when one of these rules is broken, or when a file cannot be read or a text file cannot be decoded. It does not scan `.git`, `.plan`, `LICENSES`, build output, `node_modules` or its own folder, and it skips binary files and machine-readable Debian copyright files. It checks headers and `NOTICE` entries, not whether code without a header was copied. A new donor is added to `NOTICE` (and the licence text to `LICENSES/` if new) by the task that copies it.
