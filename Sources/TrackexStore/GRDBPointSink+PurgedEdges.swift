import GRDB
import TrackexCore

/// An empty purge leaves the hub no key or time span to guard against delayed
/// edges: a late Watch transfer, or phone and imported points still waiting for
/// upload when the area was deleted. The phone retains the cutoff and the circle.
struct PurgedEdges {
    private let areas: [(circle: ZoneCircle, cutoff: Int64)]
    private let cutoff: Int64

    init?(_ tombstones: [Tombstone]) {
        areas = tombstones.compactMap { entry in
            guard case let .area(circle) = entry.target else { return nil }
            return (circle, entry.deletedMs)
        }
        guard let latest = areas.map(\.cutoff).max() else { return nil }
        cutoff = latest
    }

    /// An older fix can land behind an already uploaded successor. Send that
    /// successor again with the break, using the store's existing retry rules; one that
    /// cannot go again passes the break on (`PhoneStore.markRouteBreak`).
    /// With `batch`, the points are that batch's, about to be handed off: only a
    /// successor the hub already holds counts, the others are judged by `preparing`.
    func repairSuccessors(_ points: [Point], install received: String?, batch: Int64? = nil, _ db: Database) throws {
        var breaks = Set<Int64>()
        for point in points where point.event == nil && point.timestamp.storeMilliseconds < cutoff {
            let install = batch == nil ? received : point.uploadDeviceID
            guard let row = try neighbour(of: point, install: install, batch: batch, before: false, db) else { continue }
            if batch != nil, row["pending"] as Bool { continue }
            let next = PointRows.point(row)
            if try crosses(point, next, install: next.uploadDeviceID, previous: install, db) {
                breaks.insert(row["id"])
            }
        }
        guard !breaks.isEmpty else { return }
        let zones = ZoneSet(circles: try GRDBZoneStore.circles(db))
        for id in breaks.sorted() { try PhoneStore.markRouteBreak(id, zones: zones, db) }
    }

    /// Derive unsent breaks at upload time, so a nearer point delivered before
    /// handoff can change the edge. A quarantined detour cannot hide a crossing.
    func preparing(_ points: [Point], batch: Int64, _ db: Database) throws -> [Point] {
        try points.map { point in
            let time = point.timestamp.storeMilliseconds
            guard point.event == nil, time < cutoff else { return point }
            var result = point
            if areas.contains(where: {
                time < $0.cutoff && ZoneGeometry.distance(from: $0.circle.centre, to: point.coordinate)
                    <= $0.circle.radiusMetres + Contract.keepMarginMetres
            }) { result.keep = true }
            let install = point.uploadDeviceID
            for before in [true, false] {
                guard let row = try neighbour(of: point, install: install, batch: batch, before: before, db) else { continue }
                let other = PointRows.point(row)
                if before, try crosses(other, point, install: install, previous: other.uploadDeviceID, db) {
                    result.breakBefore = true
                }
                // The coarsest simplification must retain a detour around the rim.
                let later = max(time, other.timestamp.storeMilliseconds)
                if areas.contains(where: { area in
                    let margin = ZoneCircle(centre: area.circle.centre,
                                            radiusMetres: area.circle.radiusMetres + Contract.keepMarginMetres)
                    return later < area.cutoff && PhoneStore.entersCircle(
                        from: point.coordinate, to: other.coordinate, circle: margin)
                }) { result.keep = true }
            }
            return result
        }
    }

    private func crosses(
        _ a: Point, _ b: Point, install: String?, previous: String?, _ db: Database
    ) throws -> Bool {
        let time = b.timestamp.storeMilliseconds
        guard areas.contains(where: {
            time < $0.cutoff && PhoneStore.entersCircle(from: a.coordinate, to: b.coordinate, circle: $0.circle)
        }) else { return false }
        // Recorded gaps follow a nearer successor. Do not pin a second, permanent break.
        guard let install, install == previous else { return true }
        return try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM watch_privacy_gap
            WHERE watch_install = ? AND after_ms > ? AND after_ms < ?)
            """, arguments: [install, a.timestamp.storeMilliseconds, time]) != true
    }

    /// Restrict the indexed search to the same local day and drawable time,
    /// breaking timestamp ties by install as the hub does. Only a point already
    /// on the hub, in flight, or travelling in this batch can guard the edge.
    private func neighbour(
        of point: Point, install: String?, batch: Int64?, before: Bool, _ db: Database
    ) throws -> Row? {
        let time = point.timestamp.storeMilliseconds
        let gap = Int64(Contract.segmentGapSeconds * 1000)
        let order = before ? "DESC" : "ASC"
        let comparison = before ? "<" : ">"
        let query = try db.cachedStatement(sql: """
            SELECT \(PointRows.columns), u.point_id IS NOT NULL AS pending
            FROM point INDEXED BY point_time_source
            LEFT JOIN pending_upload u ON u.point_id = point.id
            LEFT JOIN outbox_operation o ON o.id = u.batch_id
            WHERE source = ? AND t_ms BETWEEN ? AND ? AND point.day = ?
              AND event IS NULL AND upload_withdrawn = 0
              AND (u.point_id IS NULL OR u.batch_id = ? OR o.state = 'in_flight')
              AND (t_ms != ? OR COALESCE(watch_install, '') \(comparison) ?)
            ORDER BY t_ms \(order), COALESCE(watch_install, '') \(order) LIMIT 1
            """)
        return try Row.fetchOne(query, arguments: [
            point.source.rawValue, before ? time - gap : time, before ? time : time + gap, point.day.description,
            batch, time, install ?? ""
        ])
    }
}

extension PhoneStore {
    /// At a handoff, before the batch is read: a point of it can land ahead of one the hub already holds, and only a
    /// break on that later point stops a line between the two through an area deleted since.
    static func breakStoredSuccessors(of batch: Int64, _ db: Database) throws {
        guard let edges = try PurgedEdges(Tombstone.fetchAll(db)) else { return }
        try edges.repairSuccessors(batchRows(batch, db), install: nil, batch: batch, db)
    }
}
