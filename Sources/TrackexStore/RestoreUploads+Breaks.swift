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

    /// The break a route asks for on point `id`. A point takes it when it may be sent (`maySendAgain`). Where no
    /// ordinary upload is sure to take it (withdrawn, withheld by a zone, or managed and already sent), it also goes on
    /// to the next points of its source and civil day that can, as long as no segment gap has cut the route already. A
    /// point still waiting that only its accuracy withholds keeps the break too: the zone may be gone at its handoff.
    /// With no carrier stored, the break is kept for a later one: as a gap of the Watch install, which a delivery in
    /// progress cannot overwrite, or as a debt of the live stream. With `callerOwesHidden`, the caller keeps that debt
    /// itself for a point that may not be sent and has no later one that may, so none is kept here.
    /// Returns the time of point `id` when the live stream owes its break. A delivery that saves that stream's state
    /// afterwards has to apply the debt to its own copy (`GRDBPointSink.oweInDelivery`), or its save drops it.
    @discardableResult
    static func markRouteBreak(
        _ id: Int64, zones: ZoneSet, _ db: Database, callerOwesHidden: Bool = false
    ) throws -> Int64? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT \(PointRows.columns), point.day, point.upload_withdrawn, \(pendingColumn) FROM point WHERE id = ?
            """, arguments: [id]) else { return nil }
        var hidden = true
        if !(row["upload_withdrawn"] as Bool) {
            hidden = isHidden(row, zones: zones)
            let point = PointRows.point(row)
            let withheld = zones.withholds(point)
            // With nothing waiting, the hub has a flag set already.
            if point.breakBefore && (!withheld || !(row["pending"] as Bool)) { return nil }
            if try maySendAgain(row, zones: zones, db) {
                try setBreak(id, db)
                if !withheld { return nil }
            }
        }
        let route = try routeCarriers(after: row, zones: zones, db)
        for carrier in route.marks { try setBreak(carrier, db) }
        if route.settled || callerOwesHidden && hidden && !route.passedOpen { return nil }
        return try keepRouteBreak(after: row, db)
    }

    /// Whether the point of `row` (`PointRows.columns` and `pendingColumn`), not withdrawn, may take a break: it lies
    /// outside every zone, an ordinary upload can take it, and it is waiting already or no zone withholds it.
    private static func maySendAgain(_ row: Row, zones: ZoneSet, _ db: Database) throws -> Bool {
        try !isHidden(row, zones: zones) && canCarryBreak(row["id"], db)
    }

    /// Whether the zones keep the point of `row` from being sent: it lies inside one, or it is not waiting already and
    /// one withholds it.
    private static func isHidden(_ row: Row, zones: ZoneSet) -> Bool {
        let point = PointRows.point(row)
        return zones.contains(point) || !(row["pending"] as Bool) && zones.withholds(point)
    }

    static let pendingColumn = "EXISTS (SELECT 1 FROM pending_upload u WHERE u.point_id = point.id) AS pending"

    private struct Carriers {
        var marks: [Int64] = []
        /// A point no zone withholds takes the break, or a segment gap cuts the route before one.
        var settled = false
        /// A later point the zones do not hide was seen.
        var passedOpen = false
    }

    /// The points from that of `row` on that take its break, up to the first that no zone withholds, tied times
    /// together.
    private static func routeCarriers(after row: Row, zones: ZoneSet, _ db: Database) throws -> Carriers {
        let time: Int64 = row["t_ms"]
        // A civil day cannot last this long, whatever its offsets: the search never reads the history after it.
        let later = try Row.fetchCursor(db, sql: """
            SELECT \(PointRows.columns), \(pendingColumn) FROM point
            WHERE source = ? AND day = ? AND t_ms BETWEEN ? AND ? AND id != ? AND event IS NULL AND upload_withdrawn = 0
            ORDER BY t_ms
            """, arguments: [row["source"] as String, row["day"] as String, time, time + 3 * 86_400_000,
                             row["id"] as Int64])
        let gap = Int64(Contract.segmentGapSeconds * 1000)
        var found = Carriers()
        var carrierTime: Int64?
        var last = time
        while let next = try later.next() {
            let nextTime: Int64 = next["t_ms"]
            if let carrierTime, nextTime > carrierTime, carrierTime > time { break }
            if nextTime - last > gap {
                found.settled = true
                break
            }
            last = nextTime
            if !isHidden(next, zones: zones) { found.passedOpen = true }
            guard try maySendAgain(next, zones: zones, db) else { continue }
            found.marks.append(next["id"])
            if !zones.withholds(PointRows.point(next)) { carrierTime = nextTime }
        }
        if carrierTime != nil { found.settled = true }
        return found
    }

    private static func keepRouteBreak(after row: Row, _ db: Database) throws -> Int64? {
        let source: String = row["source"]
        let time: Int64 = row["t_ms"]
        if source == PointSource.watch.rawValue {
            if let install: String = row["watch_install"] { _ = try WatchPrivacyGapRows.record(install: install, after: time, db) }
            return nil
        }
        // With points of a later day stored, the route of this one has ended.
        let ended = try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM point WHERE source = ? AND t_ms > ? AND day != ?)
            """, arguments: [source, time, row["day"] as String]) ?? false
        guard !ended, let stream = ZoneCoverage.stream(source: source, watchInstall: nil) else { return nil }
        try FilterStateRows.oweBreak(stream, db)
        return time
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

    /// The walk of `breakAtDeletedAreas` over the stored points, oldest first.
    private struct DeletedAreaWalk {
        let areas: [DeletedArea]
        var earlier: [Route: EarlierFix] = [:]
        var latest: [String: Route] = [:]
        var owed: Set<Route> = []
        var breaks: [Int64] = []
        var kept: Set<Int64> = []

        /// Takes the next point; returns its route when the point follows a crossing or an owed break.
        mutating func visit(_ row: Row) -> Route? {
            let fix = EarlierFix(id: row["id"], milliseconds: row["t_ms"],
                                 at: Coordinate(latitude: row["lat"], longitude: row["lon"]))
            let route = Route(source: row["source"], day: row["day"])
            latest[route.source] = route
            let previous = earlier.updateValue(fix, forKey: route)
            let gap = Int64(Contract.segmentGapSeconds * 1000)
            guard let previous, fix.milliseconds - previous.milliseconds <= gap else {
                owed.remove(route)
                return nil
            }
            return crosses(from: previous, to: fix) || owed.contains(route) ? route : nil
        }

        /// Whether the edge enters a deleted circle. Its ends are kept when it passes near the rim.
        private mutating func crosses(from previous: EarlierFix, to fix: EarlierFix) -> Bool {
            var crossed = false
            for area in areas where fix.milliseconds < area.cutoff
                && PhoneStore.entersCircle(from: previous.at, to: fix.at, circle: area.near) {
                kept.formUnion([previous.id, fix.id])
                if PhoneStore.entersCircle(from: previous.at, to: fix.at, circle: area.circle) { crossed = true }
            }
            return crossed
        }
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
        var walk = DeletedAreaWalk(areas: areas)
        // Points after the deletions too: one of them may have to carry an owed break.
        let rows = try Row.fetchCursor(db, sql: """
            SELECT \(PointRows.columns), point.day, \(pendingColumn) FROM point
            WHERE source != 'watch' AND event IS NULL AND upload_withdrawn = 0 ORDER BY t_ms
            """)
        while let row = try rows.next() {
            guard let route = walk.visit(row) else { continue }
            let takes = try maySendAgain(row, zones: zones, db)
            if takes { walk.breaks.append(row["id"]) }
            if takes && !zones.withholds(PointRows.point(row)) {
                walk.owed.remove(route)
            } else {
                walk.owed.insert(route)
            }
        }
        for id in walk.kept {
            try db.execute(sql: "UPDATE point SET keep = 1 WHERE id = ? AND keep = 0", arguments: [id])
        }
        for id in walk.breaks { try setBreak(id, db) }
        for route in walk.owed where walk.latest[route.source] == route {
            if let stream = ZoneCoverage.stream(source: route.source, watchInstall: nil) {
                try FilterStateRows.oweBreak(stream, db)
            }
        }
    }
}
