import Foundation
import GRDB
import TrackexCore

extension GRDBPointSink {
    /// The stream's points through the stored zones with its persisted filter state: what is left, how
    /// many raw points lay inside a zone, and the stream's new filter state. Reads only. A watch transfer ends
    /// a delivery, not the route (`acrossDeliveries`): its held point is released but the last raw point is kept,
    /// so a crossing of a phone-side zone between two transfers still gets its break (#212).
    func zoneFiltered(
        _ points: [Point], stream: String, endOfStream: Bool, acrossDeliveries: Bool = false, _ db: Database
    ) throws -> ((points: [Point], droppedInZone: Int), ZoneFilterState) {
        let zones = try GRDBZoneStore.circles(db)
        let zoneSet = ZoneSet(circles: zones)
        let inside = points.count { zoneSet.contains($0) }
        let stored = try FilterStateRows.load(stream, db)
        var state = stored
        // A watch batch older than the kept edge (one below a floor this phone never committed) is no continuation
        // of it: it is filtered on its own and leaves the stream's edge as it was.
        let late = try acrossDeliveries && Self.isLate(points, stream: stream, db)
        if late { state = ZoneFilterState() }
        var filtered = store.zoneFilter.filter(points, zones: zones, state: &state)
        if endOfStream {
            filtered += acrossDeliveries
                ? store.zoneFilter.finishDelivery(zones: zones, state: &state)
                : store.zoneFilter.finish(zones: zones, state: &state)
        }
        if late, endOfStream { state = stored }
        return ((filtered, inside), state)
    }

    /// Whether a watch batch starts at or before the latest raw fix its stream has taken in: one below a floor
    /// this phone never committed, older than batches already stored. Judged by the stream's watermark, which
    /// outlives a checkpoint scrubbed down to an owed break (round 3 medium 2).
    static func isLate(_ points: [Point], stream: String, _ db: Database) throws -> Bool {
        guard let watermark = try FilterStateRows.watermark(stream, db), let first = points.first else { return false }
        return first.timestamp.storeMilliseconds <= watermark
    }

    /// A late watch batch was filtered on its own, but it lies between stored points of its source: an edge from
    /// the stored predecessor to its first point, or from its last point to the stored successor, that crosses a
    /// zone gets a break on the later end, or history would join them through the zone (round 2 review).
    static func breakLateEdges(_ kept: [Point], watchInstall: String?, _ db: Database) throws {
        guard let first = kept.first, let last = kept.last else { return }
        let circles = try GRDBZoneStore.circles(db)
        guard !circles.isEmpty else { return }
        func crosses(_ a: Coordinate, _ b: Coordinate) -> Bool {
            circles.contains { CircleClip.crosses(from: a, to: b, circle: $0) }
        }
        let source = first.source.rawValue
        if let next = try Row.fetchOne(
            db, sql: "SELECT id, lat, lon FROM point WHERE source = ? AND t_ms > ? ORDER BY t_ms LIMIT 1",
            arguments: [source, last.timestamp.storeMilliseconds]),
            crosses(last.coordinate, Coordinate(latitude: next["lat"], longitude: next["lon"])) {
            try PhoneStore.markBreak(next["id"], db)
        }
        if let before = try Row.fetchOne(
            db, sql: "SELECT lat, lon FROM point WHERE source = ? AND t_ms < ? ORDER BY t_ms DESC LIMIT 1",
            arguments: [source, first.timestamp.storeMilliseconds]),
            crosses(Coordinate(latitude: before["lat"], longitude: before["lon"]), first.coordinate),
            let id = try Int64.fetchOne(
                db, sql: "SELECT id FROM point WHERE source = ? AND t_ms = ? AND (source != 'watch' OR watch_install IS ?)",
                arguments: [source, first.timestamp.storeMilliseconds, watchInstall]) {
            try PhoneStore.markBreak(id, db)
        }
    }
}
