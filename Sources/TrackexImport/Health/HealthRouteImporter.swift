import Foundation
import TrackexCore
import TrackexStore

/// How far an import run has got: routes finished (imported or failed to stop the run) of the routes
/// it has to read, and the points read so far.
public struct HealthImportProgress: Sendable, Hashable {
    public var done: Int
    public var total: Int
    public var pointsRead: Int

    public init(done: Int, total: Int, pointsRead: Int) {
        self.done = done
        self.total = total
        self.pointsRead = pointsRead
    }
}

/// Imports Health workout routes as source `health` through `PointSink`.
///
/// Order per run: read the batch since the stored anchor; drop the routes already recorded; read the
/// points of the rest up to `concurrency` routes at a time; commit each route (one stream and one
/// transaction per route, UUID as route id) and record it, in the batch's order, so of two recordings of one
/// trip the run keeps the one its preview kept (`RecordingCut`); only after every route of
/// the batch is committed store the new anchor. Any failure stops the run with the anchor unchanged,
/// so a route lost to a crash is read again and the store drops its duplicates, while every route
/// recorded before the failure (or before the app was stopped) is skipped on the next run. A cancelled
/// task stops the same way after the current commit and returns the report so far with `cancelled` set.
///
/// A route Health cannot read, while it can read others, is left out and counted, and the run goes on. The anchor
/// waits for it until it has failed `readAttempts` times; then it is skipped like an imported one, without
/// counting as proof that Health can be read.
public struct HealthRouteImporter: Sendable {
    /// Routes read from Health at the same time.
    public static let defaultConcurrency = 6
    /// Routes per stretch of background time.
    static let routesPerChunk = 24
    /// Routes looked up in the import record at a time.
    static let routesPerLookup = 250
    /// Failed reads (`HealthImportStateStoring.routeReadFailed`) after which a route is given up.
    static let readAttempts = 3

    let source: any HealthRouteSource
    let state: any HealthImportStateStoring
    private let sink: any PointSink
    /// The sink of one run, when every run is recorded as an import run of its own (undo, IMP-12).
    private let runSink: (@Sendable () -> any PointSink)?
    let utcOffsetMinutes: @Sendable (Date) -> Int
    let requestUpload: (@Sendable () -> Void)?
    let concurrency: Int
    private let backgroundTime: (@Sendable () async -> @Sendable () async -> Void)?

    /// `utcOffsetMinutes` is the last resort: a route takes the offset of its workout's time zone, else the one the
    /// phone or the Watch recorded near it.
    /// `requestUpload` is called once at the end of a run that stored points (also when the run stops
    /// on an error after some routes were stored); it is how a plain, non-flushing `sink` still gets
    /// the new points sent. It must return at once. `backgroundTime`, when set, is called before each
    /// chunk of routes and returns the function that ends that stretch of background time. `runSink`, when
    /// set, gives the sink each run commits through instead of `sink` (one import run per Health run).
    public init(
        source: any HealthRouteSource, state: any HealthImportStateStoring, sink: any PointSink,
        utcOffsetMinutes: @escaping @Sendable (Date) -> Int = { TimeZone.current.secondsFromGMT(for: $0) / 60 },
        requestUpload: (@Sendable () -> Void)? = nil, concurrency: Int = HealthRouteImporter.defaultConcurrency,
        backgroundTime: (@Sendable () async -> @Sendable () async -> Void)? = nil,
        runSink: (@Sendable () -> any PointSink)? = nil
    ) {
        self.source = source
        self.state = state
        self.sink = sink
        self.runSink = runSink
        self.utcOffsetMinutes = utcOffsetMinutes
        self.requestUpload = requestUpload
        self.concurrency = max(1, concurrency)
        self.backgroundTime = backgroundTime
    }

    /// Runs the import and throws the error that stopped it, if any.
    public func run(progress: (@Sendable (HealthImportProgress) -> Void)? = nil) async throws -> HealthImportReport {
        let (report, error) = await importRoutes(progress: progress)
        if let error { throw error }
        return report
    }

    /// Runs the import; `error` is what stopped it, if anything, and `report` always counts every route
    /// committed before that. The upload is requested whenever points were stored, error or not.
    public func importRoutes(
        progress: (@Sendable (HealthImportProgress) -> Void)? = nil
    ) async -> (report: HealthImportReport, error: (any Error)?) {
        var report = HealthImportReport()
        var failure: (any Error)?
        do {
            try await run(into: &report, progress: progress)
        } catch {
            failure = error
        }
        if report.stored > 0 { requestUpload?() }
        return (report, failure)
    }

    private func run(
        into report: inout HealthImportReport, progress: (@Sendable (HealthImportProgress) -> Void)?
    ) async throws {
        let anchor = try await state.healthAnchor()
        // A cancel ends the anchored read at once, like a route read; a late answer is dropped.
        let batch: HealthRouteBatch
        do {
            if Task.isCancelled { throw CancellationError() }
            let source = source
            batch = try await abandoningOnCancel { try await source.routes(since: anchor) }
        } catch is CancellationError {
            report.cancelled = true
            return
        }
        // The batch's routes stay readable until the run ends.
        defer { withExtendedLifetime(batch.lease) {} }
        guard let pending = try await pendingRoutes(of: batch.routeIDs, into: &report) else { return }
        batch.lease?.keep(only: pending)
        try await importPending(pending, into: &report, progress: progress)
        if !report.cancelled, report.routesToRetry == 0, batch.newAnchor != anchor {
            try await state.setHealthAnchor(batch.newAnchor)
            report.anchorAdvanced = true
        }
    }

    /// The routes of `ids` not recorded as imported, in their order, for a run: `report` counts every route looked
    /// up. Nil when the run was cancelled, which it then says, without a count: only a finished lookup knows how many
    /// routes there were to import, and the screen says "0 of 12".
    func pendingRoutes(of ids: [UUID], into report: inout HealthImportReport) async throws -> [UUID]? {
        do {
            return try await pendingRoutes(of: ids) { seen, imported in
                report.routesSeen += seen
                report.routesAlreadyImported += imported
            }
        } catch is CancellationError {
            report.cancelled = true
            (report.routesSeen, report.routesAlreadyImported) = (0, 0)
            return nil
        }
    }

    /// The routes of `ids` not recorded as imported, in their order. They are looked up `routesPerLookup` at a time,
    /// and a cancelled task throws `CancellationError` between two lookups. `lookedUp` gets each lookup's number of
    /// routes and how many of them were imported.
    func pendingRoutes(of ids: [UUID], lookedUp: (Int, Int) -> Void = { _, _ in }) async throws -> [UUID] {
        var pending: [UUID] = []
        try Task.checkCancellation()
        for start in stride(from: 0, to: ids.count, by: Self.routesPerLookup) {
            let group = Array(ids[start..<min(start + Self.routesPerLookup, ids.count)])
            let imported = try await state.importedRoutes(among: group)
            try Task.checkCancellation()
            let new = group.filter { !imported.contains($0) }
            lookedUp(group.count, group.count - new.count)
            pending += new
        }
        return pending
    }

    /// Reads and commits `pending` a chunk of background time at a time; a cancel sets `cancelled` and
    /// returns after the current commit.
    func importPending(
        _ pending: [UUID], into report: inout HealthImportReport,
        progress: (@Sendable (HealthImportProgress) -> Void)?, rules: PreviewRules? = nil
    ) async throws {
        if let rules, await !rules.unchanged() {
            report.rulesChanged = true
            return
        }
        progress?(HealthImportProgress(done: 0, total: pending.count, pointsRead: 0))
        let sink = runSink?() ?? self.sink
        var unreadable: [UnreadableRoute] = []
        var start = 0
        while start < pending.count {
            if Task.isCancelled {
                report.cancelled = true
                return
            }
            let chunk = Array(pending[start..<min(start + Self.routesPerChunk, pending.count)])
            let end = await backgroundTime?()
            let offset = start
            do {
                unreadable += try await importChunk(chunk, sink: sink, into: &report, rules: rules) { done, pointsRead in
                    progress?(HealthImportProgress(done: offset + done, total: pending.count, pointsRead: pointsRead))
                }
            } catch is HealthRulesChanged {
                await end?()
                report.rulesChanged = true
                return
            } catch is CancellationError {
                // A cancel stops between routes: what was committed stays, the run ends without an error.
                await end?()
                report.cancelled = true
                return
            } catch {
                await end?()
                throw error
            }
            await end?()
            start += chunk.count
        }
        try await settle(unreadable, readable: pending.count - unreadable.count, into: &report)
        if report.routesToRetry == 0 { await finishImportRun(of: sink) }
    }

    /// Counts the routes that could not be read, and gives up the ones that failed too often. When there were several
    /// and none could be read, the trouble is Health's and not theirs: that stops the run with nothing counted.
    private func settle(
        _ unreadable: [UnreadableRoute], readable: Int, into report: inout HealthImportReport
    ) async throws {
        if readable == 0, unreadable.count > 1, let first = unreadable.first { throw first.error }
        for route in unreadable {
            report.routesUnreadable += 1
            if try await state.routeReadFailed(route.id) >= Self.readAttempts {
                try await state.markRouteExhausted(route.id)
            } else {
                report.routesToRetry += 1
            }
        }
    }

    /// Reads the chunk's routes `concurrency` at a time and commits each one, on this task only: the store sees one
    /// writer and the state one caller. Returns the routes Health could not read. A cancel throws
    /// `CancellationError` once the current commit is done.
    private func importChunk(
        _ ids: [UUID], sink: any PointSink, into report: inout HealthImportReport,
        rules: PreviewRules?, routeDone: (Int, Int) -> Void
    ) async throws -> [UnreadableRoute] {
        var unreadable: [UnreadableRoute] = []
        var done = 0
        try await readRoutes(ids) { id, read in
            if let rules, await !rules.unchanged() { throw HealthRulesChanged() }
            switch read {
            case let .success(route):
                do {
                    try await commit(id, route, sink: sink, rules: rules?.revision, into: &report)
                } catch StoreError.rulesChanged {
                    // A change between the check above and the write: the transaction wrote nothing.
                    throw HealthRulesChanged()
                }
            case let .failure(error):
                unreadable.append(UnreadableRoute(id: id, error: error))
            }
            done += 1
            routeDone(done, report.pointsRead)
        }
        return unreadable
    }

    /// What became of one route's commit.
    private struct Committed: Sendable {
        var pointsRead = 0
        var skipped = 0
        var overlapping = 0
        var receipt = PointSinkReceipt()
        /// Set when the store took the route but it could not be recorded as imported.
        var recordError: (any Error)?
    }

    /// With `rules`, a sink that can (`RulesCheckedSink`) checks them inside the commit's transaction.
    private func commit(
        _ id: UUID, _ route: ReadRoute, sink: any PointSink, rules: StoreRulesRevision?,
        into report: inout HealthImportReport
    ) async throws {
        // Commit and record in a task of its own, which a cancel of the run does not reach: a route is
        // written and recorded whole or not started. A commit the store took always counts, even when
        // recording the route fails afterwards; that error then stops the run.
        let state = state
        let presentOffset = utcOffsetMinutes
        let committed = try await Task { () async throws -> Committed in
            var result = Committed()
            let (offset, _) = try await route.offset(recordedIn: sink as? any HeldRecordingReading, else: presentOffset)
            let (points, skipped) = Self.sanitised(route.points, offset: offset)
            result.pointsRead = points.count
            result.skipped = skipped
            let cut = try await RecordingCut.committing(points, source: .health, to: sink)
            result.overlapping = cut.overlapping
            let origin = PointOrigin.health(routeID: id.uuidString)
            if !cut.points.isEmpty, let rules, let checked = sink as? any RulesCheckedSink {
                result.receipt = try await checked.commit(cut.points, origin: origin, endOfStream: true, rules: rules)
            } else if !cut.points.isEmpty {
                result.receipt = try await sink.commit(cut.points, origin: origin, endOfStream: true)
            }
            do {
                try await state.markRouteImported(id, source: .health)
            } catch {
                result.recordError = error
            }
            return result
        }.value
        report.pointsRead += committed.pointsRead
        report.skipped += committed.skipped
        report.overlapping += committed.overlapping
        report.routesImported += 1
        report.stored += committed.receipt.stored
        report.droppedInZone += committed.receipt.droppedInZone
        report.droppedByTombstone += committed.receipt.droppedByTombstone
        report.duplicates += committed.receipt.duplicates
        if let recordError = committed.recordError { throw recordError }
    }

    static func mapped(_ raw: [HealthRoutePoint], offset: @Sendable (Date) -> Int) -> [Point] {
        sanitised(raw, offset: offset).points
    }

    /// The route as points, oldest first. A fix with an impossible position or time, or a known
    /// accuracy worse than 100 m, is left out and counted; unknown values stay unknown.
    static func sanitised(_ raw: [HealthRoutePoint], offset: @Sendable (Date) -> Int)
        -> (points: [Point], skipped: Int) {
        let usable = raw.filter { p in
            ImportSanity.plausible(p.timestamp) && ImportSanity.validCoordinate(p.latitude, p.longitude)
                && ImportSanity.accuracy(p.horizontalAccuracy) != nil
        }
        let points = usable.sorted { $0.timestamp < $1.timestamp }.enumerated().map { index, p in
            Point(
                timestamp: p.timestamp, utcOffsetMinutes: offset(p.timestamp), latitude: p.latitude,
                longitude: p.longitude, altitude: ImportSanity.altitude(p.altitude),
                horizontalAccuracy: ImportSanity.accuracy(p.horizontalAccuracy) ?? -1,
                speed: ImportSanity.nonNegative(p.speed), course: ImportSanity.course(p.course),
                source: .health, breakBefore: index == 0)
        }
        return (points, raw.count - usable.count)
    }
}
