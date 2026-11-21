import Foundation
import TrackexCore

public struct HealthImportReport: Sendable, Hashable {
    public var routesSeen = 0
    public var routesImported = 0
    /// Routes whose UUID was already recorded as imported (their points are not read again).
    public var routesAlreadyImported = 0
    public var pointsRead = 0
    public var stored = 0
    public var droppedInZone = 0
    public var droppedByTombstone = 0
    public var duplicates = 0
    /// Points left out: an impossible position or time, or a known accuracy worse than 100 m.
    public var skipped = 0
    public var anchorAdvanced = false
    /// The run was cancelled: every route counted above is whole and recorded, the rest is left for the
    /// next run and the anchor is unchanged.
    public var cancelled = false

    public init() {}
}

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
/// task stops the same way between routes and returns the report so far with `cancelled` set.
public struct HealthRouteImporter: Sendable {
    /// Routes read from Health at the same time.
    public static let defaultConcurrency = 6
    /// Routes per stretch of background time.
    static let routesPerChunk = 24

    private let source: any HealthRouteSource
    private let state: any HealthImportStateStoring
    private let sink: any PointSink
    private let utcOffsetMinutes: @Sendable (Date) -> Int
    private let requestUpload: (@Sendable () -> Void)?
    private let concurrency: Int
    private let backgroundTime: (@Sendable () async -> @Sendable () async -> Void)?

    /// `requestUpload` is called once at the end of a run that stored points (also when the run stops
    /// on an error after some routes were stored); it is how a plain, non-flushing `sink` still gets
    /// the new points sent. It must return at once. `backgroundTime`, when set, is called before each
    /// chunk of routes and returns the function that ends that stretch of background time.
    public init(
        source: any HealthRouteSource, state: any HealthImportStateStoring, sink: any PointSink,
        utcOffsetMinutes: @escaping @Sendable (Date) -> Int = { TimeZone.current.secondsFromGMT(for: $0) / 60 },
        requestUpload: (@Sendable () -> Void)? = nil, concurrency: Int = HealthRouteImporter.defaultConcurrency,
        backgroundTime: (@Sendable () async -> @Sendable () async -> Void)? = nil
    ) {
        self.source = source
        self.state = state
        self.sink = sink
        self.utcOffsetMinutes = utcOffsetMinutes
        self.requestUpload = requestUpload
        self.concurrency = max(1, concurrency)
        self.backgroundTime = backgroundTime
    }

    public func run(progress: (@Sendable (HealthImportProgress) -> Void)? = nil) async throws -> HealthImportReport {
        var report = HealthImportReport()
        do {
            try await run(into: &report, progress: progress)
        } catch {
            if report.stored > 0 { requestUpload?() }
            throw error
        }
        if report.stored > 0 { requestUpload?() }
        return report
    }

    private func run(
        into report: inout HealthImportReport, progress: (@Sendable (HealthImportProgress) -> Void)?
    ) async throws {
        let anchor = try await state.healthAnchor()
        let batch = try await source.routes(since: anchor)
        var pending: [UUID] = []
        for id in batch.routeIDs {
            report.routesSeen += 1
            if try await state.isRouteImported(id) {
                report.routesAlreadyImported += 1
            } else {
                pending.append(id)
            }
        }
        progress?(HealthImportProgress(done: 0, total: pending.count, pointsRead: 0))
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
                try await importChunk(chunk, into: &report) { done, pointsRead in
                    progress?(HealthImportProgress(done: offset + done, total: pending.count, pointsRead: pointsRead))
                }
            } catch {
                await end?()
                // A cancel stops between routes: what was committed stays, the run ends without an error.
                if Task.isCancelled {
                    report.cancelled = true
                    return
                }
                throw error
            }
            await end?()
            start += chunk.count
        }
        if batch.newAnchor != anchor {
            try await state.setHealthAnchor(batch.newAnchor)
            report.anchorAdvanced = true
        }
    }

    /// Reads the chunk's routes `concurrency` at a time and commits each one, in the order the reads
    /// finish, on this task only: the store sees one writer and the state one caller.
    private func importChunk(
        _ ids: [UUID], into report: inout HealthImportReport, routeDone: (_ done: Int, _ pointsRead: Int) -> Void
    ) async throws {
        let source = source
        try await withThrowingTaskGroup(of: (UUID, [HealthRoutePoint]).self) { group in
            var next = 0
            func startRead() {
                let id = ids[next]
                next += 1
                group.addTask { (id, try await source.points(ofRoute: id)) }
            }
            while next < min(concurrency, ids.count) { startRead() }
            var done = 0
            while let (id, raw) = try await group.next() {
                // Checked before the commit, so a cancel never leaves a route half written or half counted.
                if Task.isCancelled {
                    group.cancelAll()
                    throw CancellationError()
                }
                if next < ids.count { startRead() }
                try await commit(id, raw, into: &report)
                done += 1
                routeDone(done, report.pointsRead)
            }
        }
    }

    private func commit(_ id: UUID, _ raw: [HealthRoutePoint], into report: inout HealthImportReport) async throws {
        let (points, skipped) = Self.sanitised(raw, offset: utcOffsetMinutes)
        report.pointsRead += points.count
        report.skipped += skipped
        // Commit and record in a task of its own, which a cancel of the run does not reach: a route is
        // written and recorded whole or not started, so the counts below always match the store.
        let sink = sink
        let state = state
        let receipt = try await Task { () throws -> PointSinkReceipt in
            var receipt = PointSinkReceipt()
            if !points.isEmpty {
                receipt = try await sink.commit(points, origin: .health(routeID: id.uuidString), endOfStream: true)
            }
            try await state.markRouteImported(id, source: .health)
            return receipt
        }.value
        report.routesImported += 1
        report.stored += receipt.stored
        report.droppedInZone += receipt.droppedInZone
        report.droppedByTombstone += receipt.droppedByTombstone
        report.duplicates += receipt.duplicates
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
