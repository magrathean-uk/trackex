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

    public init(
        source: any HealthRouteSource, state: any HealthImportStateStoring, sink: any PointSink,
        utcOffsetMinutes: @escaping @Sendable (Date) -> Int = { TimeZone.current.secondsFromGMT(for: $0) / 60 }
    ) {
        self.source = source
        self.state = state
        self.sink = sink
        self.utcOffsetMinutes = utcOffsetMinutes
    }

    public func run() async throws -> HealthImportReport {
        var report = HealthImportReport()
        let anchor = try await state.healthAnchor()
        let batch = try await source.routes(since: anchor)
        for id in batch.routeIDs {
            report.routesSeen += 1
            if try await state.isRouteImported(id) {
                report.routesAlreadyImported += 1
                continue
            }
            let points = Self.mapped(try await source.points(ofRoute: id), offset: utcOffsetMinutes)
            report.pointsRead += points.count
            let receipt = try await sink.commit(points, origin: .health(routeID: id.uuidString), endOfStream: true)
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
        return report
    }

    static func mapped(_ raw: [HealthRoutePoint], offset: @Sendable (Date) -> Int) -> [Point] {
        raw.sorted { $0.timestamp < $1.timestamp }.enumerated().map { index, p in
            Point(
                timestamp: p.timestamp, utcOffsetMinutes: offset(p.timestamp), latitude: p.latitude,
                longitude: p.longitude, altitude: p.altitude,
                horizontalAccuracy: p.horizontalAccuracy >= 0 ? p.horizontalAccuracy : -1,
                speed: p.speed >= 0 ? p.speed : -1, course: p.course >= 0 ? p.course : -1,
                source: .health, breakBefore: index == 0)
        }
    }
}
