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

    public init() {}
}

/// Imports Health workout routes as source `health` through `PointSink`.
///
/// Order per run: read the batch since the stored anchor; for each route not yet recorded, read its
/// points and commit them (one stream per route, UUID as route id); record the route; only after
/// every route of the batch is committed store the new anchor. Any failure stops the run with the
/// anchor unchanged, so a route lost to a crash is read again and the store drops its duplicates.
public struct HealthRouteImporter: Sendable {
    private let source: any HealthRouteSource
    private let state: any HealthImportStateStoring
    private let sink: any PointSink
    private let utcOffsetMinutes: @Sendable (Date) -> Int
    private let requestUpload: (@Sendable () -> Void)?

    /// `requestUpload` is called once at the end of a run that stored points (also when the run stops
    /// on an error after some routes were stored); it is how a plain, non-flushing `sink` still gets
    /// the new points sent. It must return at once.
    public init(
        source: any HealthRouteSource, state: any HealthImportStateStoring, sink: any PointSink,
        utcOffsetMinutes: @escaping @Sendable (Date) -> Int = { TimeZone.current.secondsFromGMT(for: $0) / 60 },
        requestUpload: (@Sendable () -> Void)? = nil
    ) {
        self.source = source
        self.state = state
        self.sink = sink
        self.utcOffsetMinutes = utcOffsetMinutes
        self.requestUpload = requestUpload
    }

    public func run() async throws -> HealthImportReport {
        var report = HealthImportReport()
        do {
            try await run(into: &report)
        } catch {
            if report.stored > 0 { requestUpload?() }
            throw error
        }
        if report.stored > 0 { requestUpload?() }
        return report
    }

    private func run(into report: inout HealthImportReport) async throws {
        let anchor = try await state.healthAnchor()
        let batch = try await source.routes(since: anchor)
        for id in batch.routeIDs {
            report.routesSeen += 1
            if try await state.isRouteImported(id) {
                report.routesAlreadyImported += 1
                continue
            }
            let (points, skipped) = Self.sanitised(try await source.points(ofRoute: id), offset: utcOffsetMinutes)
            report.pointsRead += points.count
            report.skipped += skipped
            var receipt = PointSinkReceipt()
            if !points.isEmpty {
                receipt = try await sink.commit(points, origin: .health(routeID: id.uuidString), endOfStream: true)
            }
            try await state.markRouteImported(id, source: .health)
            report.routesImported += 1
            report.stored += receipt.stored
            report.droppedInZone += receipt.droppedInZone
            report.droppedByTombstone += receipt.droppedByTombstone
            report.duplicates += receipt.duplicates
        }
        if batch.newAnchor != anchor {
            try await state.setHealthAnchor(batch.newAnchor)
            report.anchorAdvanced = true
        }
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
