import Foundation
import GRDB
import TrackexCore

/// The points that can carry a break to the hub again. A point that a hub with managed history took and that is not
/// waiting for upload cannot: queuing it again only leaves a batch the managed send refuses. A withdrawn point or one a
/// zone withholds cannot either. The break it owes goes to the next point that can.
extension PhoneStore {
    /// Whether an ordinary upload can take the point: it has no managed position, or it is still waiting anyway.
    static func canCarryBreak(_ id: Int64, _ db: Database) throws -> Bool {
        let query = try db.cachedStatement(sql: """
            SELECT NOT EXISTS (SELECT 1 FROM point_input_position WHERE point_id = ?)
                OR EXISTS (SELECT 1 FROM pending_upload WHERE point_id = ?)
            """)
        return try Bool.fetchOne(query, arguments: [id, id]) ?? false
    }

    /// The break a route asks for on point `id`, or, where that point cannot carry it, on the next points of its source
    /// and civil day that can, as long as no segment gap has cut the route already. With none stored, the break is kept
    /// for a later one: as a gap of the Watch install, which a delivery in progress cannot overwrite, or as a debt of
    /// the live stream.
    static func markRouteBreak(_ id: Int64, zones: ZoneSet, _ db: Database) throws {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT \(PointRows.columns), point.day, point.upload_withdrawn FROM point WHERE id = ?
            """, arguments: [id]) else { return }
        let point = PointRows.point(row)
        let clear = !(row["upload_withdrawn"] as Bool) && !zones.withholds(point)
        if clear && point.breakBefore { return }
        if try clear && canCarryBreak(id, db) {
            try markBreak(id, db)
            return
        }
        // A route the segment gap cuts already needs nothing.
        guard let carriers = try routeCarriers(after: row, zones: zones, db)
        else { return }
        for carrier in carriers { try markBreak(carrier, db) }
        if carriers.isEmpty { try keepRouteBreak(after: row, db) }
    }

    /// The first points from that of `row` on that can carry its break, tied times together. Empty when none is stored;
    /// nil when a segment gap comes first.
    private static func routeCarriers(after row: Row, zones: ZoneSet, _ db: Database) throws -> [Int64]? {
        let time: Int64 = row["t_ms"]
        let later = try Row.fetchCursor(db, sql: """
            SELECT \(PointRows.columns) FROM point
            WHERE source = ? AND day = ? AND t_ms >= ? AND id != ? AND event IS NULL AND upload_withdrawn = 0
            ORDER BY t_ms
            """, arguments: [row["source"] as String, row["day"] as String, time, row["id"] as Int64])
        let gap = Int64(Contract.segmentGapSeconds * 1000)
        var carriers: [Int64] = []
        var carrierTime = time
        var last = time
        while let next = try later.next() {
            let nextTime: Int64 = next["t_ms"]
            if !carriers.isEmpty && nextTime > carrierTime && carrierTime > time { break }
            if nextTime - last > gap { return carriers.isEmpty ? nil : carriers }
            last = nextTime
            if try !zones.withholds(PointRows.point(next)) && canCarryBreak(next["id"], db) {
                carriers.append(next["id"])
                carrierTime = nextTime
            }
        }
        return carriers
    }

    private static func keepRouteBreak(after row: Row, _ db: Database) throws {
        let source: String = row["source"]
        let time: Int64 = row["t_ms"]
        if source == PointSource.watch.rawValue {
            if let install: String = row["watch_install"] { _ = try WatchPrivacyGapRows.record(install: install, after: time, db) }
            return
        }
        // With points of a later day stored, the route of this one has ended.
        let ended = try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM point WHERE source = ? AND t_ms > ? AND day != ?)
            """, arguments: [source, time, row["day"] as String]) ?? false
        if !ended, let stream = ZoneCoverage.stream(source: source, watchInstall: nil) {
            try FilterStateRows.oweBreak(stream, db)
        }
    }

    /// One route as the hub draws it: the points of one source on one civil day.
    private struct Route: Hashable {
        let source: String
        let day: String
    }

    private struct EarlierFix {
        let id: Int64
        let milliseconds: Int64
        let at: Coordinate
    }

    private struct DeletedArea {
        let circle: ZoneCircle
        /// The circle and the margin in which the hub keeps a vertex.
        let near: ZoneCircle
        let cutoff: Int64
    }

    /// The hub set its own breaks where a deleted area cut a route, on points the copy may not hold, and it keeps no
    /// circle to set them again on points that arrive after the deletion. The phone has the circles, so the points
    /// carry the breaks: one whose edge from the fix before it on its source and day enters the area, both older than
    /// the deletion, starts a new line, and the ends of an edge near the rim are kept as vertices. Where that point
    /// cannot carry the break, the next one of the route that can does; with no later point of the source stored, the
    /// live stream owes it. A Watch point gets both at its upload (`PurgedWatchEdges`).
    static func breakAtDeletedAreas(zones: ZoneSet, _ db: Database) throws {
        let areas = try Tombstone.fetchAll(db).compactMap { entry -> DeletedArea? in
            guard case let .area(circle) = entry.target else { return nil }
            let near = ZoneCircle(centre: circle.centre, radiusMetres: circle.radiusMetres + Contract.keepMarginMetres)
            return DeletedArea(circle: circle, near: near, cutoff: entry.deletedMs)
        }
        guard !areas.isEmpty else { return }
        let gap = Int64(Contract.segmentGapSeconds * 1000)
        var earlier: [Route: EarlierFix] = [:]
        var latest: [String: Route] = [:]
        var owed: Set<Route> = []
        var breaks: [Int64] = []
        var kept: Set<Int64> = []
        // Points after the deletions too: one of them may have to carry an owed break.
        let rows = try Row.fetchCursor(db, sql: """
            SELECT \(PointRows.columns), point.day FROM point
            WHERE source != 'watch' AND event IS NULL AND upload_withdrawn = 0 ORDER BY t_ms
            """)
        while let row = try rows.next() {
            let fix = EarlierFix(id: row["id"], milliseconds: row["t_ms"],
                                 at: Coordinate(latitude: row["lat"], longitude: row["lon"]))
            let route = Route(source: row["source"], day: row["day"])
            latest[route.source] = route
            defer { earlier[route] = fix }
            guard let previous = earlier[route], fix.milliseconds - previous.milliseconds <= gap else {
                owed.remove(route)
                continue
            }
            var crossed = false
            for area in areas where fix.milliseconds < area.cutoff
                && entersCircle(from: previous.at, to: fix.at, circle: area.near) {
                kept.formUnion([previous.id, fix.id])
                if entersCircle(from: previous.at, to: fix.at, circle: area.circle) { crossed = true }
            }
            guard crossed || owed.contains(route) else { continue }
            if try !zones.withholds(PointRows.point(row)) && canCarryBreak(fix.id, db) {
                breaks.append(fix.id)
                owed.remove(route)
            } else {
                owed.insert(route)
            }
        }
        for id in kept {
            try db.execute(sql: "UPDATE point SET keep = 1 WHERE id = ? AND keep = 0", arguments: [id])
        }
        for id in breaks { try markBreak(id, db) }
        for route in owed where latest[route.source] == route {
            if let stream = ZoneCoverage.stream(source: route.source, watchInstall: nil) {
                try FilterStateRows.oweBreak(stream, db)
            }
        }
    }
}
