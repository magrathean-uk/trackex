# Trackex Swift seams (interface 9)

Frozen with `docs/api/hub-v1.md`. The declarations compile in `Sources/TrackexCore/Seams/` (contract module; read-only for every other module). Every Sources module depends on `TrackexCore` in `Package.swift`, and the iPhone and watch app targets link the `TrackexCore` product (`project.yml`), so every consumer in the ARCHITECTURE.md ownership map reaches the seams with `import TrackexCore`. A change needs a DECISIONS.md entry and a contract task.

## Rules
- Swift 6 language mode with complete strict concurrency. Every protocol is `Sendable`; every value type is `Sendable`, and `Hashable` except the generic wrappers `HubResult` and `HistoryValue` and `AppEnvironment`, which holds the service existentials (`Contract` is a caseless namespace).
- The seams import only Foundation, CoreGraphics (`GlowRendering`) and SwiftUI (`FeatureEntry`, behind `#if canImport(SwiftUI)`), so `TrackexCore` builds for iOS, watchOS and the macOS test host. Core Location, HealthKit, WatchConnectivity and UserNotifications stay in the implementing modules under `#if os(iOS) || os(watchOS)`.
- Concrete types take a name other than their seam's, so a file importing both modules never sees two types of one name: for example `GRDBPointSink`, `StoreOutbox`, `OutboxDeletionCoordinator`, `HubClient`, `HistoryStore`, `PhoneWatchdog`, `GlowRenderCore`, `JSONLinesDiagnosticsLog`, `ZoneFilter`, `CoreLocationSampleSource`. Milestone text that names a seam (for example "`DeletionCoordinator` deletes locally") means the module's implementation of it.
- Tests use the real implementation or a scripted conformer of the seam; no seam is mocked by subclassing.

## Value types

| File | Types |
|---|---|
| `Contract.swift` | `Contract`: the hub-v1 constants (`simplificationTolerancesMetres` `[2, 8, 25, 60]`, `keepMarginMetres` 60 = `KEEP_MARGIN_M`, `segmentGapSeconds` 600, `sourceOverlapSeconds` 120, `visitRadiusMetres` 50, `rimToleranceMetres` 0.1, `earthRadiusMetres`, `maxOverlandFeatures` 1000, `maxWatchBatchPoints` 500, `circleRadiusRange` 10...5000, `watchContextSchema` 1 (the phone context), `watchFloorContextSchema` 2 (the watch context)) |
| `Point.swift` | `Point` (interface 1 fields), `PointSource` (with `priority`), `PointEvent`, `Coordinate`, `ZoneCircle`, `LocalDay` (`YYYY-MM-DD`, `Comparable`, `Codable` as a string) |
| `LocationSampleSource.swift` | `LocationSample`, `LocationAuthorization`, `LocationBlock`, `LocationEvent`, `LocationSessionHandle` |
| `PointSink.swift` | `WatchBatchKey`, `PointOrigin`, `PointSinkReceipt` |
| `ZoneFiltering.swift` | `ZoneFilterState` |
| `Outbox.swift` | `OutboxStatus` |
| `DeletionCoordinator.swift` | `DeletionTarget`, `DeletionID`, `DeletionTicket`, `DeletionState` |
| `HubAPI.swift` | `HubInvitation`, `HubCredential`, `PairingState`, `HubResult`, `TrackPeriod`, `DaySummary`, `DaysPage`, `DayDetailPage`, `TrackLine`, `DayTrack`, `TracksPage`, `HubError` |
| `HistoryReading.swift` | `HistoryOrigin`, `HistoryValue`, `DayDetail`, `TrackSet` |
| `Watchdog.swift` | `WatchdogReason`, `WatchdogAction` |
| `GlowRendering.swift` | `GlowProjection` (protocol), `GlowStyle` |
| `DiagnosticsLog.swift` | `DiagnosticsKind`, `DiagnosticsValue`, `DiagnosticsEvent` |
| `ZoneStoring.swift` | `Zone` |
| `AppEnvironment.swift` | `BuildIdentity`, `AppEnvironment` |

`Point` is declared here as the frozen field set. Its behaviour (day key at the point's own offset, `PointSpacing`, the Overland and JSON codecs, `Codable` conformance) is M01-T01's work in `TrackexCore/Model` and `TrackexCore/Codec`, as extensions; those files must not declare a second `Point`. `Point.importRun` (DEC-060) is the token of the phone import run that stored an imported point; it is set only on points read for upload and sent as `trackex_import_run`, never part of interface 1 JSON.

## Point identity contract for #16

Migration `0022-watch-point-identity` (`Sources/TrackexStore/Schema.swift`) gives the phone database these keys, and `HistoryStore.pendingUnion` uses them for pending points. Times in keys are UTC milliseconds, rounded as in the store. The phone database uses `(milliseconds, source)` for every non-Watch source and `(milliseconds, watch, watch install UUID)` for a Watch point with a known install. A legacy Watch row with no install has its own unknown identity at that millisecond; keep the null, at most one such row, and never infer an install from a timestamp or a later batch. A known install at the same millisecond is a separate row, even if it may be a replay of the unknown row. Their relationship cannot be recovered from the old data.

| Case | Required result |
|---|---|
| Two Watch installs, same millisecond | Keep both rows and their original install UUIDs; upload both as separate hub keys. |
| Same Watch install and millisecond replayed | One row; a duplicate carrying a break updates that exact row and its upload, subject to existing withdrawal rules. |
| Legacy Watch row with missing install | Preserve null and the row; upload with the existing phone-install fallback. A known install at the same millisecond is kept separately, with no claim that they are distinct physical fixes. |
| Import repeated after phone reinstall | Keep the existing local `(milliseconds, source)` rule; send `health`, `gpx` and `timeline` under `import`, so the hub deduplicates the re-import across phone installs. |
| Phone and other non-Watch points | Preserve local `(milliseconds, source)` uniqueness and the existing source-specific hub device IDs. |

Identity travels with each stored row, including synthetic and break-carrying points, through batch materialisation, ordinary, background and rescue sends, retries and repacking. A timestamp-to-install dictionary is insufficient; the upload seam must associate identity with each point without relying on timestamp or array reordering. Existing interface 2 wire keys and interface 5 day/area deletion and import undo remain unchanged. A duplicate break must target the exact identity, not an arbitrary row sharing its time and source. Preview and its `seen` keys must agree with commit for each supported origin; import preview and undo retain their non-Watch keys. Watch batch acknowledgements remain per install and sequence and occur only after the transaction commits. Deletion removes all matching rows and pending references, preserves existing ordering and tombstones, and replay cannot resurrect deleted points.

Day detail from published hubs has no `device_id`. Preserve every hub point and union early and late local pending snapshots by their full local identity, after the existing deletion and undo scrubs. For Watch points, do not suppress a pending row merely because a hub point has the same time and source: include the ambiguous pending row until it leaves the early/late pending union. This can temporarily display a duplicate during an upload or when viewing a cached reply; neither position nor time proves hub ownership. Keep the existing non-Watch merge behaviour and deterministic ordering. Acknowledgement during a read must still retain the early row for that read; a subsequent fresh hub read supplies the acknowledged row, while a stale cache can still omit it. Apply existing break and deletion rules after merging. No hub rollout is required for this conservative behaviour. If exact cross-source reconciliation later becomes necessary, first deploy a backward-compatible optional device ID in every day-detail page and cache decoder, then use full keys only when the field is present; older hubs and old caches keep the conservative rule. Do not infer IDs for their responses.

An older app cannot safely open a database that has migrated: do not claim an in-place downgrade is safe.

## Seams and implementers

| Seam | Implemented in | Task |
|---|---|---|
| `LocationSampleSource` | `TrackexTracking` | M01-T04, M03-T04 |
| `PointSink` | `TrackexStore` | M03-T03 |
| `ZoneFiltering` | `TrackexCore/Zones/ZoneFilter.swift` | M03-T02 |
| `ZoneStoring` | `TrackexStore` | M03-T03 |
| `Outbox`, `DeletionCoordinator` | `TrackexHubClient/Outbox` | M03-T06 |
| `HubAPI` | `TrackexHubClient` | M03-T05 |
| `HistoryReading` | `TrackexHistory` | M05-T01 |
| `Watchdog` | `TrackexTracking/Watchdog` | M03-T07 |
| `GlowRendering` | `TrackexUI/Map/Render` | M05-T02 |
| `DiagnosticsLog` | `TrackexDiagnostics` | M01-T02 |
| `AppEnvironment`, `FeatureEntry` | built by the iOS shell; adopted by each `App/iOS/<Name>/<Name>Feature.swift` | M01-T06, M03-T09 and the feature tasks |

## `LocationSampleSource`

```swift
public protocol LocationSampleSource: Sendable {
    func authorization() -> LocationAuthorization
    @MainActor func beginSessions() -> any LocationSessionHandle
    func updates() -> LocationSubscription
    func waitUntilOutside(_ zones: [ZoneCircle]) async throws
}
```

Core Location behind a protocol (Teslatlas `LocationSampleSource` pattern): `beginSessions` creates the Always service session and starts the relaunch monitoring, also synchronously within a background relaunch; no background activity session is held, so nothing stays in the Dynamic Island (DEC-049); `updates` returns one closeable `LocationSubscription`: its `stream` yields `.sample`, `.stationary`, `.visit(.arrived | .left, sample)` and `.blocked`; `replay` holds the events Core Location delivered before the consumer existed (oldest first, with their arrival times), which the consumer handles before the stream; `epoch` is the source's subscription count, so an unheard event from a lower epoch is known to predate the subscription; `overflow()` counts events the full buffer dropped. To shut down, the consumer calls `finishProducing()`, which stops the source from producing, then drains what the stream already buffered until it ends. `waitUntilOutside` stops full-accuracy updates and returns once the device has left every given zone (zone sleep), throwing `CancellationError` when cancelled. Tests drive the engine with a scripted conformer.

## `PointSink`: transaction semantics (interfaces 7 and 8)

```swift
public protocol PointSink: Sendable {
    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt
    func ackedSeq(installID: UUID) async throws -> Int
    func raiseFloor(installID: UUID, ackedThrough: Int) async throws -> PointSinkReceipt
}
public enum PointOrigin { case phone, watch(WatchBatchKey), health(routeID:), gpx(routeID:), timeline(routeID:) }
```

The only input of the phone store. One `commit` is one GRDB write transaction that, in order:
1. For `.watch(key)`: if `(key.installID, key.seq)` is already recorded or held above a gap, writes no point and returns `repeatedBatch = true` with the current `ackedSeq`. A `breakBefore` the copy carries and the kept batch lacks is set on the held batch or on the stored point, which is then queued for upload again (`queuedGapCarrier`). A stored point cannot carry the break when a zone covers or withholds it, when its upload was withdrawn, or when a hub with managed history has taken it and it is not waiting for upload. The break then goes to later points of the same source and day that can carry it, unless a segment gap already cuts the route. When none is stored, it is kept for a later point, as a gap record of the Watch install or as a debt of the stream that also outlasts a sampling gap. No position is kept for it.
2. First leaves out each point that a delete removed and its tombstone cannot cover (recorded by time, source and day), which counts in `droppedByTombstone`. A Watch batch that starts at or before the latest raw fix its stream has taken in, such as a delayed delivery below a floor, is filtered and finished on its own, so it does not continue the stream's last raw edge. A break it needs goes on the stored or held point that follows it, or, when there is none, is owed by the stream. Then reads the stored zones in this transaction and applies them through `ZoneFiltering`, carrying the stream's persisted `ZoneFilterState` (one per stream: the phone; each watch `installID`; each import route). With `endOfStream` it also releases the held point, through `finish`, or through `finishDelivery` for a Watch batch, which keeps the last raw point for the next delivery.
3. Leaves out every point whose instant or local date lies outside years 1 to 9999 (`droppedWithoutDate`; step 2 never makes a rim point there). A break it carried passes to the next point of the stream.
4. Drops every point that matches a tombstone (its local day for a day tombstone, inside the circle for an area tombstone) and is older than that tombstone's `deleted_at`. It also drops a point whose `(milliseconds, source)` key an import undo has removed or has still to remove, including the rest of an unfinished undo, even if a later import files it under another day. Both count in `droppedByTombstone`. A held point that a tombstone covers leaves the stream state in the same commit, with only its break or gap kept. A last raw position that a tombstone covers is removed once no held point depends on it. Zone writes and deletes also remove covered positions from saved filter states and held batches.
5. Ignores points whose local identity is already stored (`duplicates`), using the point identity contract above.
6. Writes each remaining point with one pending-upload row, and the stream's new `ZoneFilterState`.
7. For `.watch(key)`: records `(installID, seq)` and stores the new `acked_seq`, the highest `n` such that batches `1...n` of that install are all recorded. A batch after a gap is stored but leaves `acked_seq` where it was.

Nothing is visible before the transaction commits; a throw means nothing was written. The receipt reports `stored`, `droppedInZone`, `droppedWithoutDate`, `droppedByTombstone`, `duplicates` and, for a watch batch, `ackedSeq` and `repeatedBatch`. The watch receiver publishes the interface 7 context only after `commit` returns, and on every launch republishes `ackedSeq(installID:)` (0 when nothing was committed).

A held batch whose gap never closes (another Watch install sends, or it has waited 24 hours when the store opens) is written with a break in place of the gap. When it is older than what its stream has taken in, that break goes on its own first point and nothing is owed to the newer route.

Import preview (`GRDBPointSink.preview`) runs the same zone, tombstone, undo exclusion and duplicate rules in a read transaction and writes no point, filter state or pending row. It also carries the line starts of earlier previewed routes in memory. The preview's `StoreRulesRevision` is checked inside each commit's write transaction; a changed revision throws `StoreError.rulesChanged`.

An import that must break the line before points already stored uses `LineCommittingSink` (declared in `TrackexImport`, implemented by `GRDBPointSink`). Its `commit(_:origin:endOfStream:startingLines:rules:)` writes the new points and those breaks in one transaction, so a failure leaves neither. A long import commits in blocks, and each line start goes with the first block that needs it.

`raiseFloor(installID:ackedThrough:)` applies the watch's floor (interface 7, schema 2, DEC-056) in one write transaction. When `ackedThrough` is not above the stored `acked_seq` it writes nothing and returns `floorRaised = false` with the current `ackedSeq`. Otherwise it stores `acked_seq = ackedThrough`, or higher where the batches right above it were already released and recorded (`committed_seq`, the highest `n` such that this phone itself committed `1..n`, does not move, and the `(installID, seq)` records above it are kept), commits and records every held batch at or below `ackedThrough` in sequence order through the normal filtered path (its points are idempotent at the hub), then commits the held batches that follow on from `ackedThrough + 1` as a gap-closing commit does. A later `commit` of a batch at or below `acked_seq` is a repeat only when this phone committed it (at or below `committed_seq`, or recorded); otherwise it is committed and recorded, and the ack does not move. An `ackedThrough` outside `0...Contract.maxWatchSeq` throws `StoreError.invalidSequence`. The receipt has `floorRaised = true`, the new `ackedSeq` and the counts of the committed held points. The receiver applies it to a schema 2 watch context with `acked_seq > 0` and, when the floor moved, publishes the context with the new acknowledgement. A replayed context (`WatchInbound.storedWatchContext`: the saved copy at launch, `receivedApplicationContext` at activation) of an install other than the current one only raises that install's floor.

## `ZoneFiltering` and `ZoneFilterState`

```swift
public struct ZoneFilterState: Sendable, Hashable {
    public var previousRaw: Point?
    public var previousRawInside: Bool
    public var held: Point?
}
public protocol ZoneFiltering: Sendable {
    func filter(_ points: [Point], zones: [ZoneCircle], state: inout ZoneFilterState) -> [Point]
    func finish(zones: [ZoneCircle], state: inout ZoneFilterState) -> [Point]
}
```

Input is one time-ordered stream; output follows hub-v1 interfaces 1 and 3: no point inside the union of the zones, and no measured point whose accuracy leaves that open; a synthetic rim point where the track leaves the outside and one, with `breakBefore`, where it re-enters; a raw edge between two outside points that crosses a zone becomes two rim points with a break; `keep` on every point that, or whose raw edge to a neighbour, lies within `Contract.keepMarginMetres` of a zone; no rim point inside another circle. Nothing of an uncertain fix is stored. When no earlier position is kept after one is discarded, the next clear point gets `breakBefore` and, with any zone, `keep`, so the clear end of the unjudged edge stays. A point that arrived with its own `breakBefore` gets no `keep` for this reason. The last outside point is held in `held` until its successor's raw edge is known, because that edge can set its `keep`; `finish` releases it. Split invariance: for any split of an input into `a` and `b`, `filter(a) + filter(b) + finish` equals `filter(a + b) + finish` when the same state value is carried through.

The active filter belongs to whoever runs the stream: `PhoneStore` holds the one `GRDBPointSink` uses for commits and previews, and the Watch's `PointRecorder` holds its own. Both default to `ZoneFilter`. `AppEnvironment` carries no filter.

## `Outbox`

```swift
public protocol Outbox: Sendable {
    func flush() async
    func status() async throws -> OutboxStatus
    func statusUpdates() -> AsyncStream<OutboxStatus>
}
```

One FIFO of `batch` and `delete` operations in the store. A batch (at most `Contract.maxOverlandFeatures` points) is formed from pending rows in one transaction before its first attempt and sent through `HubAPI.ingest`; its points leave pending state only when the hub replied `{"result":"ok"}`. An operation is sent only after every earlier one was acknowledged or quarantined. `HubError.rejected` quarantines the operation with its points (kept, counted in `OutboxStatus`); `unreachable` and `server` stop the flush with backoff. Concurrent `flush` calls coalesce. Flushes run on new points, on relaunch and from a background URLSession. `FlushingPointSink` starts the ones for new points; where the app says that points may gather (in the background, with a recording that keeps the process running), it starts at most one a minute for the phone's own points, or one once 20 of them wait, and still flushes at once on an arrival, a stop, an entry into a zone and a Watch batch. While the process runs (in front, or kept running by a location session) batches are sent in process; a batch goes to the background URLSession only when the app is about to be suspended mid-send or was launched for that session, and stays in flight until its task completes.

## `DeletionCoordinator`

```swift
public protocol DeletionCoordinator: Sendable {
    func delete(_ target: DeletionTarget) async throws -> DeletionTicket
    func state(of id: DeletionID) async throws -> DeletionState
    func updates(for id: DeletionID) -> AsyncStream<DeletionState>
    func pending() async throws -> [DeletionTicket]
    func refusedDays() async throws -> [DeletionTicket]
}
```

`delete` removes the matching points, markers and their rows from batches not yet sent and records a permanent tombstone (`.day` key or `.area` circle, `deleted_at`) in one transaction, returning the local count; it lets a batch in flight finish and enqueues the hub delete behind it. `DeletionState` is `.pending(localDeleted:)` until the hub replied `{"deleted": n}`, then `.confirmed(localDeleted:hubDeleted:)`, or `.quarantined` on a refusal. Deleting the same day again while the first deletion still waits moves its cutoff; once the hub has answered, it asks the hub again. `refusedDays` lists the days whose deletion the hub refused and nothing has replaced: a refused deletion is never sent again, but `delete` with a new confirmation makes a new one, and the hub's answer to it settles both. The UI reports completion only on `.confirmed`, then calls `HistoryReading.invalidate(after:)`.

## `HubAPI`

The protocol is `HubAPI` in `Sources/TrackexCore/Seams/HubAPI.swift`; read its members there. They fall into four groups:

- pairing: `pairingState`, `pair`, `rotate`, `revoke`;
- managed recovery ([restore-recovery.md](restore-recovery.md)): `historyStatus`, `managedHistoryKnown`, `inputAcceptance`, `inputUploadsUseManagedRecovery`, `deletionReceipt`, `inputReceipt`. Except for the first, which reads as `.legacy`, their defaults answer false or nil, so a conformer without recovery need not implement them;
- uploads and history: `ingest`, also with `watchPrivacyGaps` for the gaps the Watch left inside zones, `days`, `day`, `tracks`;
- deletions: `deleteDay` and `deleteArea`, each also with `before:`, which limits a deletion to points recorded before that time, and `deleteKeys`.

`deleteKeys` (DEC-058, DEC-060) is the hub side of an import undo: one import source, the run token of the import (`Point.importRun`, sent on its points as `trackex_import_run`) and 1 to 1000 timestamps; anything else is refused before a byte is sent. `DeleteKeysReply` is `{"deleted": n, "kept": m}`, `kept` counting keys the hub left because another import wrote them.

Typed requests for hub-v1 interfaces 2, 4, 5 and 6 over a session pinned to `HubCredential.tlsPin` (SHA-256 of the leaf DER; any other certificate is `HubError.pinMismatch` before a byte is sent). The bearer lives only in the Keychain. `ingest` returns only on exactly `{"result":"ok"}`; each point goes out under `identity.deviceID(for:)` (`Contract.uploadDeviceID`): `identity.install` is `AppEnvironment.installID`, and a watch point takes the watch install its batch came from, which the store keeps per point (`PhoneStore.batchUpload`, DEC-059). `ingest(_:deviceID:)` is the same with no watch installs. History calls return `.notModified` on 304 and `.fresh(value, etag:)` otherwise. `rotate` sets `HubCredential.atMaxLifetime` when the reply carries `"reason":"max_lifetime"` (G must re-pair). Errors map to `HubError`: 401 `unauthorized` on bearer routes, 401 `invitation_invalid` from `pair` is `rejected(status: 401, code: "invitation_invalid", message:)`, other 4xx `rejected(status:code:message:)`, 5xx `server`, no connection `unreachable`, a 2xx body that fails its schema `malformedReply`.

## `HistoryReading`

```swift
public protocol HistoryReading: Sendable {
    func days(from: LocalDay, to: LocalDay) async throws -> HistoryValue<[DaySummary]>
    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail>
    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet>
    func clipCircles() async throws -> [ZoneCircle]
    func purgedAreas() async throws -> [PurgedArea]
    func invalidate(after target: DeletionTarget) async
}
```

Fetches through `HubAPI` with `If-None-Match`, follows every cursor page, caches replies on disk and serves the cache (`origin == .cache`) when the hub is unreachable. `day` merges the phone's not-yet-uploaded points. Every value, fetched or cached, has the tombstones applied: a tombstoned day is removed; an area tombstone clips the days up to its `deleted_at` like a zone. `clipCircles` returns the zones for the renderer, hit-testing and export; area tombstones are already applied to the values, so a route recorded after a purge stays visible once its zone is removed. `purgedAreas` returns every area tombstone with its `deleted_at` and confirmation time: a view that keeps a value read earlier (the map's loaded levels, a day's points, a GPX export with its rounding guard) applies them to it, each only to what was recorded before it (`PurgedArea`).

## `Watchdog`

```swift
public protocol Watchdog: Sendable {
    func appDidLaunch(authorization: LocationAuthorization) async
    func didRecord(_ point: Point) async
    func handleTap(_ reason: WatchdogReason) async -> WatchdogAction
}
```

One notification per episode for `locationOff` and `locationDowngraded` (checked on each launch) and `notRunningWhileMoving` (a location trigger on leaving a circle around the last recorded position, moved by `didRecord` and by each exit, radius from a setting with a named default; the alert is scheduled at the exit for 60 seconds later and taken back when a point is stored, the engine sleeps in a zone or tracking stops). `handleTap` ends the episode and returns `.rearmTracking` or `.openLocationSettings`. It never alerts for the watch or during a still period.

## `GlowRendering`

```swift
public protocol GlowRendering: Sendable {
    func draw(_ tracks: [DayTrack], in context: CGContext, projection: some GlowProjection,
              clipCircles: [ZoneCircle], style: GlowStyle)
}
```

CoreGraphics only, host-testable on macOS. Clips out every circle first (`GlowProjection.unitsPerMetre` sizes them), then strokes each `TrackLine` on its own (never joining two) with an additive blend, alpha growing with `visits`, coloured by speed on a fixed scale when `style.colourBySpeed`.

## `DiagnosticsLog`

```swift
public protocol DiagnosticsLog: Sendable {
    func record(_ event: DiagnosticsEvent)
}
```

Appends one JSON line `{"t","device","build","commit","kind","fields"}` per event; `device`, `build` and `commit` come from the `BuildIdentity` the log was made with. Kinds: `session`, `fix`, `transfer`, `heartbeat`, `launch`, `wake`, `zone`, `alert`, `rearm`, `import`. `record` never blocks the caller and never throws.

## `ZoneStoring`

```swift
public protocol ZoneStoring: Sendable {
    func zones() async throws -> [Zone]
    func save(_ zone: Zone) async throws
    func remove(id: UUID) async throws
    func updates() -> AsyncStream<[Zone]>
}
```

The store's zone table, read by `PointSink` and the watch context publisher, edited by the zones feature. `updates()` ends when a read fails; the context publisher then observes again after a growing wait, at most a minute. A radius outside `Contract.circleRadiusRange` is refused.

The phone uses the latest zone list from `updates()` to decide when to sleep while recording. It also uses the list to filter the saved stay and the journal of unconfirmed points, even when idle. When observation ends, the engine discards the list, wakes from zone sleep and tries again after a pause. A recording already in progress continues without zone sleep. Starting a recording opens a new observation and waits for its first list before processing events.

While the list is unavailable, the engine keeps the last saved state and defers any new write that contains a position. A write with no open stay and no point is not deferred: an end of stream without points, such as that of a stop, is saved at once, so a relaunch replays it. A journal that also holds a point is deferred as a whole. Once a fresh list arrives, the engine filters the pending state against it and saves the result. Delivery continues in order throughout. `PointSink` checks the zone table in its own transaction before storing any point.

## `AppEnvironment`

```swift
public struct AppEnvironment: Sendable {
    public var build: BuildIdentity
    public var installID: String
    public var location: any LocationSampleSource
    public var pointSink: any PointSink
    public var plainPointSink: any PointSink
    public var zones: any ZoneStoring
    public var outbox: any Outbox
    public var deletions: any DeletionCoordinator
    public var hub: any HubAPI
    public var history: any HistoryReading
    public var watchdog: any Watchdog
    public var renderer: any GlowRendering
    public var diagnostics: any DiagnosticsLog
    public var routeTiles: (any RouteTileProviding)?
}
```

The iOS shell (`App/iOS/TrackexApp.swift`) builds one value at launch from the concrete modules and passes it to every feature entry. `installID` is a UUID string persisted at first launch, independent of pairing, and is the fallback `device_id` for phone and legacy unknown-install Watch uploads. `build` carries `CFBundleVersion` and `TrackexCommit` from Info.plist. `plainPointSink` is the store's sink without the upload flush after every commit, for imports; it defaults to `pointSink`. `routeTiles` supplies hub route tiles to the all-time map; nil draws every route from the history.

## Feature entries

```swift
@MainActor
public protocol FeatureEntry {
    associatedtype Entry: View
    static func launch(_ environment: AppEnvironment)   // default: does nothing
    static func entry(_ environment: AppEnvironment) -> Entry
}
```

Each feature folder declares one entry type adopting it: `WatchFeature` (`App/iOS/Watch/WatchFeature.swift`), `ZonesFeature`, `MapFeature`, `DayFeature`, `ImportFeature`. The shell calls `launch` once per process launch from `didFinishLaunching` (background relaunches included, before any scene; it starts background work such as the watch context publisher and Health background delivery and presents no UI) and places `entry` in its navigation. For example:

```swift
enum MapFeature: FeatureEntry {
    static func entry(_ environment: AppEnvironment) -> some View { MapRoot(history: environment.history) }
}
```
