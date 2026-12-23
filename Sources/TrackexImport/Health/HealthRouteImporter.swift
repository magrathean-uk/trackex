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
/// points of the rest up to `concurrency` routes at a time; commit each route as it arrives (one
/// stream and one transaction per route, UUID as route id) and record it; only after every route of
/// the batch is committed store the new anchor. Any failure stops the run with the anchor unchanged,
/// so a route lost to a crash is read again and the store drops its duplicates, while every route
/// recorded before the failure (or before the app was stopped) is skipped on the next run. A cancelled
/// task stops the same way after the current commit and returns the report so far with `cancelled` set.
public struct HealthRouteImporter: Sendable {
    /// Routes read from Health at the same time.
    public static let defaultConcurrency = 6
    /// Routes per stretch of background time.
    static let routesPerChunk = 24

    private let source: any HealthRouteSource
    private let state: any HealthImportStateStoring
    private let sink: any PointSink
    /// The sink of one run, when every run is recorded as an import run of its own (undo, IMP-12).
    private let runSink: (@Sendable () -> any PointSink)?
    private let utcOffsetMinutes: @Sendable (Date) -> Int
    private let requestUpload: (@Sendable () -> Void)?
    private let concurrency: Int
    private let backgroundTime: (@Sendable () async -> @Sendable () async -> Void)?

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
        var pending: [UUID] = []
        for id in batch.routeIDs {
            report.routesSeen += 1
            if try await state.isRouteImported(id) {
                report.routesAlreadyImported += 1
            } else {
                pending.append(id)
            }
        }
        try await importPending(pending, into: &report, progress: progress)
        if !report.cancelled, batch.newAnchor != anchor {
            try await state.setHealthAnchor(batch.newAnchor)
            report.anchorAdvanced = true
        }
    }

    /// Reads and commits `pending` a chunk of background time at a time; a cancel sets `cancelled` and
    /// returns after the current commit.
    private func importPending(
        _ pending: [UUID], into report: inout HealthImportReport,
        progress: (@Sendable (HealthImportProgress) -> Void)?, rules: PreviewRules? = nil
    ) async throws {
        if let rules, await !rules.unchanged() {
            report.rulesChanged = true
            return
        }
        progress?(HealthImportProgress(done: 0, total: pending.count, pointsRead: 0))
        let sink = runSink?() ?? self.sink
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
                try await importChunk(chunk, sink: sink, into: &report, rules: rules) { done, pointsRead in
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
        await finishImportRun(of: sink)
    }

    /// Reads the chunk's routes `concurrency` at a time and commits each one, in the order the reads
    /// finish, on this task only: the store sees one writer and the state one caller. A cancel throws
    /// `CancellationError` once the current commit is done; reads still outstanding are cancelled and,
    /// if they do not stop, abandoned, so the run never waits for them.
    private func importChunk(
        _ ids: [UUID], sink: any PointSink, into report: inout HealthImportReport,
        rules: PreviewRules?, routeDone: (Int, Int) -> Void
    ) async throws {
        let source = source
        try await withThrowingTaskGroup(of: (UUID, [HealthRoutePoint]).self) { group in
            var next = 0
            func startRead() {
                let id = ids[next]
                next += 1
                group.addTask { (id, try await abandoningOnCancel { try await source.points(ofRoute: id) }) }
            }
            while next < min(concurrency, ids.count) { startRead() }
            var done = 0
            while let (id, raw) = try await group.next() {
                // Checked before the commit, so a cancel never leaves a route half written or half counted.
                if Task.isCancelled {
                    group.cancelAll()
                    throw CancellationError()
                }
                if let rules, await !rules.unchanged() {
                    group.cancelAll()
                    throw HealthRulesChanged()
                }
                if next < ids.count { startRead() }
                do {
                    try await commit(id, raw, sink: sink, rules: rules?.revision, into: &report)
                } catch StoreError.rulesChanged {
                    // A change between the check above and the write: the transaction wrote nothing.
                    group.cancelAll()
                    throw HealthRulesChanged()
                }
                done += 1
                routeDone(done, report.pointsRead)
                if Task.isCancelled {
                    group.cancelAll()
                    throw CancellationError()
                }
            }
        }
    }

    /// What a run would import now, writing nothing: the routes added since the stored anchor that are
    /// not recorded as imported, read `concurrency` at a time and checked against the store in the order
    /// the reads finish. Neither the anchor nor the route record changes. The plan names those routes, so
    /// `importRoutes(of:)` commits exactly them. A cancelled task throws `CancellationError` at once; reads
    /// still outstanding are cancelled and, if they do not stop, abandoned. `progress` counts routes read of
    /// the routes to read.
    public func preview(
        with previewer: any ImportPreviewing, progress: (@Sendable (HealthImportProgress) -> Void)? = nil
    ) async throws -> HealthImportPlan {
        // The revision goes first: a zone or deletion changed during the dry run makes the plan stale.
        let revision = try await previewer.rulesRevision()
        let anchor = try await state.healthAnchor()
        try Task.checkCancellation()
        let source = source
        let batch = try await abandoningOnCancel { try await source.routes(since: anchor) }
        var pending: [UUID] = []
        for id in batch.routeIDs where try await !state.isRouteImported(id) {
            pending.append(id)
        }
        progress?(HealthImportProgress(done: 0, total: pending.count, pointsRead: 0))
        var tally = ImportPreviewTally()
        let utcOffsetMinutes = utcOffsetMinutes
        try await withThrowingTaskGroup(of: (UUID, [HealthRoutePoint]).self) { group in
            var next = 0
            func startRead() {
                let id = pending[next]
                next += 1
                group.addTask { (id, try await abandoningOnCancel { try await source.points(ofRoute: id) }) }
            }
            while next < min(concurrency, pending.count) { startRead() }
            var done = 0
            while let (id, raw) = try await group.next() {
                try Task.checkCancellation()
                if next < pending.count { startRead() }
                let (points, skipped) = Self.sanitised(raw, offset: utcOffsetMinutes)
                try await tally.add(
                    points, origin: .health(routeID: id.uuidString), skipped: skipped, previewer: previewer)
                done += 1
                progress?(HealthImportProgress(done: done, total: pending.count, pointsRead: tally.preview.points))
            }
        }
        var plan = HealthImportPlan(preview: tally.preview, routeIDs: pending, anchor: anchor, newAnchor: batch.newAnchor)
        plan.rules = PreviewRules(revision: revision, previewer: previewer)
        return plan
    }

    /// With `rules`, a sink that can (`RulesCheckedSink`) checks them inside the commit's transaction.
    private func commit(
        _ id: UUID, _ raw: [HealthRoutePoint], sink: any PointSink, rules: StoreRulesRevision?,
        into report: inout HealthImportReport
    ) async throws {
        let (points, skipped) = Self.sanitised(raw, offset: utcOffsetMinutes)
        report.pointsRead += points.count
        report.skipped += skipped
        // Commit and record in a task of its own, which a cancel of the run does not reach: a route is
        // written and recorded whole or not started. A commit the store took always counts, even when
        // recording the route fails afterwards; that error then stops the run.
        let state = state
        let (receipt, recordError) = try await Task { () throws -> (PointSinkReceipt, (any Error)?) in
            var receipt = PointSinkReceipt()
            let origin = PointOrigin.health(routeID: id.uuidString)
            if !points.isEmpty, let rules, let checked = sink as? any RulesCheckedSink {
                receipt = try await checked.commit(points, origin: origin, endOfStream: true, rules: rules)
            } else if !points.isEmpty {
                receipt = try await sink.commit(points, origin: origin, endOfStream: true)
            }
            do {
                try await state.markRouteImported(id, source: .health)
            } catch {
                return (receipt, error)
            }
            return (receipt, nil)
        }.value
        report.routesImported += 1
        report.stored += receipt.stored
        report.droppedInZone += receipt.droppedInZone
        report.droppedByTombstone += receipt.droppedByTombstone
        report.duplicates += receipt.duplicates
        if let recordError { throw recordError }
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

/// Runs `operation` in a task of its own and returns its result, or throws `CancellationError` as soon
/// as the caller is cancelled. The operation is cancelled too; if it ignores that (a HealthKit query
/// that cannot be stopped), it is left to finish and its result is dropped.
func abandoningOnCancel<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let once = ResumeOnce<T>()
    let inner = Task {
        do {
            once.resume(.success(try await operation()))
        } catch {
            once.resume(.failure(error))
        }
    }
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { once.attach($0) }
    } onCancel: {
        inner.cancel()
        once.resume(.failure(CancellationError()))
    }
}

/// A continuation resumed by the first of several results, whether it arrives before or after the
/// continuation is attached; later results are dropped.
final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    private var result: Result<T, any Error>?

    /// True once a result has arrived; later ones are dropped.
    var isFinished: Bool { lock.withLock { result != nil } }

    func attach(_ continuation: CheckedContinuation<T, any Error>) {
        let ready = lock.withLock { () -> Result<T, any Error>? in
            if let result { return result }
            self.continuation = continuation
            return nil
        }
        if let ready { continuation.resume(with: ready) }
    }

    func resume(_ value: Result<T, any Error>) {
        let waiting = lock.withLock { () -> CheckedContinuation<T, any Error>? in
            guard result == nil else { return nil }
            result = value
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(with: value)
    }
}

extension HealthRouteImporter {
    /// Imports exactly the routes of a confirmed preview, whatever has arrived in Health since: routes that
    /// arrived later wait for the next run. Before each route, and again inside each route's write transaction, the
    /// store's rules revision is checked against the preview's; when it differs nothing more is committed and the
    /// report has `rulesChanged` set. A previewed route another run has imported meanwhile is skipped and counted
    /// in `routesAlreadyImported`. The anchor
    /// moves to the preview's only when every previewed route is in and no other run has moved it, so nothing
    /// after it is ever skipped.
    public func importRoutes(
        of plan: HealthImportPlan, progress: (@Sendable (HealthImportProgress) -> Void)? = nil
    ) async -> (report: HealthImportReport, error: (any Error)?) {
        var report = HealthImportReport()
        var failure: (any Error)?
        do {
            var pending: [UUID] = []
            for id in plan.routeIDs {
                report.routesSeen += 1
                if try await state.isRouteImported(id) {
                    report.routesAlreadyImported += 1
                } else {
                    pending.append(id)
                }
            }
            try await importPending(
                pending, into: &report, progress: progress, rules: plan.rules)
            if !report.cancelled, !report.rulesChanged, plan.newAnchor != plan.anchor, try await state.healthAnchor() == plan.anchor {
                try await state.setHealthAnchor(plan.newAnchor)
                report.anchorAdvanced = true
            }
        } catch {
            failure = error
        }
        if report.stored > 0 { requestUpload?() }
        return (report, failure)
    }
}
