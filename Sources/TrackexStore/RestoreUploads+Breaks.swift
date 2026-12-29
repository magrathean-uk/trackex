import Foundation
import GRDB
import TrackexCore

/// The breaks a restore sets or sends again. A point that a hub with managed history took and that is not waiting for
/// upload cannot carry one: queuing it again only leaves a batch the managed send refuses. A point inside a zone
/// cannot either. The break it owes goes to the next point that can.
extension PhoneStore {
    /// Whether an ordinary upload can take the point: it has no managed position, or it is still waiting anyway.
    private static func canCarryRestoreBreak(_ id: Int64, _ db: Database) throws -> Bool {
        let query = try db.cachedStatement(sql: """
            SELECT NOT EXISTS (SELECT 1 FROM point_input_position WHERE point_id = ?)
                OR EXISTS (SELECT 1 FROM pending_upload WHERE point_id = ?)
            """)
        return try Bool.fetchOne(query, arguments: [id, id]) ?? false
    }

    private struct ZoneGroup {
        var covered = false
        var outside: [Int64] = []
        var installs: Set<String> = []

        mutating func add(_ row: Row, zones: ZoneSet) {
            if row["upload_withdrawn"] as Bool || zones.contains(Coordinate(latitude: row["lat"], longitude: row["lon"])) {
                covered = true
                if let install: String = row["watch_install"] { installs.insert(install) }
            } else {
                outside.append(row["id"])
            }
        }
    }

    /// `ZoneCoverage.markWithdrawnBreaks` over the whole history of one source, for a restore: the same walk, with
    /// tied times resolved as one group, but only a point an ordinary upload can take carries the break.
    static func markRestoreZoneBreaks(source: String, zones: ZoneSet, _ db: Database) throws {
        var owed = false
        var owedInstalls: Set<String> = []
        var breaks: [Int64] = []
        func finish(_ group: ZoneGroup) throws {
            owedInstalls.formUnion(group.installs)
            var carriers: [Int64] = []
            if owed || group.covered { carriers = try group.outside.filter { try canCarryRestoreBreak($0, db) } }
            breaks.append(contentsOf: carriers)
            if group.covered {
                owed = true
            } else if !carriers.isEmpty {
                owed = false
                owedInstalls.removeAll()
            }
        }
        do {
            let walk = try Row.fetchCursor(db, sql: """
                SELECT id, t_ms, lat, lon, watch_install, upload_withdrawn FROM point WHERE source = ? ORDER BY t_ms
                """, arguments: [source])
            var time: Int64?
            var group = ZoneGroup()
            while let row = try walk.next() {
                let rowTime: Int64 = row["t_ms"]
                if let time, time != rowTime {
                    try finish(group)
                    group = ZoneGroup()
                }
                group.add(row, zones: zones)
                time = rowTime
            }
            if time != nil { try finish(group) }
        }
        for id in breaks { try markBreak(id, db) }
        guard owed else { return }
        if source == PointSource.watch.rawValue {
            for install in owedInstalls { try FilterStateRows.oweBreak("watch:\(install)", db) }
        } else if let stream = ZoneCoverage.stream(source: source, watchInstall: nil) {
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
            SELECT id, t_ms, day, lat, lon, source FROM point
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
            if try !zones.contains(fix.at) && canCarryRestoreBreak(fix.id, db) {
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
