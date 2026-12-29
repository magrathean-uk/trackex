import Foundation
import GRDB
import TrackexCore

/// One delivery after the zones: what is left of it and what the stream carries on with.
struct ZoneFiltered {
    var points: [Point]
    /// The raw points the zones withheld.
    var droppedInZone: Int
    var state: ZoneFilterState
    /// A late batch ended in a break, which the newer stream does not carry.
    var lateBreakOwed: Bool
}

extension GRDBPointSink {
    /// The stream's points through the stored zones with its persisted filter state (`checkpoint`): what is left,
    /// how many raw points the zones withheld, the stream's new filter state and whether a late batch ended in a
    /// break (`ZoneFiltered`). Reads only. A watch transfer ends
    /// a delivery, not the route (`acrossDeliveries`): its held point is released but the last raw point is kept,
    /// so a crossing of a phone-side zone between two transfers still gets its break (#212).
    func zoneFiltered(
        _ points: [Point], from checkpoint: FilterStateRows.Checkpoint, endOfStream: Bool,
        acrossDeliveries: Bool = false, _ db: Database
    ) throws -> ZoneFiltered {
        let zones = try GRDBZoneStore.circles(db)
        let zoneSet = ZoneSet(circles: zones)
        let inside = points.count { zoneSet.withholds($0) }
        let stored = checkpoint.state
        var state = stored
        // A watch batch older than the kept edge (one below a floor this phone never committed) is no continuation
        // of it: it is filtered and finished on its own, also mid-stream, and leaves the stream's edge as it was.
        let late = acrossDeliveries && Self.isLate(points, watermark: checkpoint.watermark)
        if late { state = ZoneFilterState() }
        var filtered = store.zoneFilter.filter(points, zones: zones, state: &state)
        if endOfStream || late {
            filtered += acrossDeliveries
                ? store.zoneFilter.finishDelivery(zones: zones, state: &state)
                : store.zoneFilter.finish(zones: zones, state: &state)
        }
        let lateBreakOwed = late && state.previousRawInside
        if late { state = stored }
        return ZoneFiltered(points: filtered, droppedInZone: inside, state: state, lateBreakOwed: lateBreakOwed)
    }

    /// `points` without those whose local date lies outside years 1 to 9999: the `day` column cannot hold it, and
    /// no other day is right. The rest of the delivery is stored. A break one of them carried passes to the next
    /// point: here, to the one `state` holds back, or through `state` to the next delivery. A `late` batch has left
    /// `state` as the stream had it, further on, so its break is not owed there.
    static func withoutImpossibleDates(_ points: [Point], state: inout ZoneFilterState, late: Bool) -> [Point] {
        var kept: [Point] = []
        var owed = false
        for var p in points {
            if owed { p.breakBefore = true }
            owed = !p.hasDay && p.breakBefore
            if p.hasDay { kept.append(p) }
        }
        guard owed, !late else { return kept }
        if state.held == nil { state.previousRawInside = true } else { state.held?.breakBefore = true }
        return kept
    }

    /// A late batch's trailing break goes on what follows its last fix `time`, not on the newer stream's next
    /// point: the next stored fix of this install, or the held one when that comes first. With neither, the stream
    /// owes it.
    static func breakFollower(of time: Date, watchInstall: String, state: inout ZoneFilterState, _ db: Database) throws {
        let after = time.storeMilliseconds
        let next = try Row.fetchOne(db, sql: """
            SELECT id, t_ms FROM point WHERE source = 'watch' AND watch_install IS ? AND t_ms > ? ORDER BY t_ms LIMIT 1
            """, arguments: [watchInstall, after])
        let nextMs: Int64? = next?["t_ms"]
        if let held = state.held, held.timestamp.storeMilliseconds > after,
           nextMs.map({ held.timestamp.storeMilliseconds < $0 }) ?? true {
            state.held?.breakBefore = true
        } else if let next {
            try PhoneStore.markEligibleBreak(next["id"], zones: ZoneSet(circles: try GRDBZoneStore.circles(db)), db)
        } else {
            state.previousRawInside = true
        }
    }

    /// Whether a watch batch starts at or before the latest raw fix its stream has taken in: one below a floor
    /// this phone never committed, older than batches already stored. Judged by the stream's watermark, which
    /// outlives a checkpoint scrubbed down to an owed break (round 3 medium 2).
    static func isLate(_ points: [Point], watermark: Int64?) -> Bool {
        guard let watermark, let first = points.first else { return false }
        return first.timestamp.storeMilliseconds <= watermark
    }

    /// A late watch batch was filtered on its own, but it lies between stored points of its source: an edge from
    /// the stored predecessor to its first point, or from its last point to the stored successor, that crosses a
    /// zone gets a break on the later end, or history would join them through the zone (round 2 review).
    static func breakLateEdges(_ kept: [Point], watchInstall: String?, _ db: Database) throws {
        guard let first = kept.first, let last = kept.last else { return }
        let circles = try GRDBZoneStore.circles(db)
        guard !circles.isEmpty else { return }
        let zones = ZoneSet(circles: circles)
        func crosses(_ a: Coordinate, _ b: Coordinate) -> Bool {
            circles.contains { CircleClip.crosses(from: a, to: b, circle: $0) }
        }
        let source = first.source.rawValue
        func neighbours(_ time: Int64, before: Bool) throws -> [Row] {
            let comparison = before ? "<=" : ">="
            let aggregate = before ? "MAX" : "MIN"
            let strict = before ? "<" : ">"
            return try Row.fetchAll(db, sql: """
                SELECT id, lat, lon, t_ms FROM point WHERE source = ? AND t_ms IN (
                    SELECT \(aggregate)(t_ms) FROM point WHERE source = ? AND t_ms \(comparison) ?
                    AND NOT (t_ms = ? AND (source != 'watch' OR watch_install IS ?))
                    UNION SELECT \(aggregate)(t_ms) FROM point WHERE source = ? AND t_ms \(strict) ?)
                """, arguments: [source, source, time, time, watchInstall, source, time])
        }
        let firstTime = first.timestamp.storeMilliseconds
        let lastTime = last.timestamp.storeMilliseconds
        let firstID = try Int64.fetchOne(db, sql: """
            SELECT id FROM point WHERE source = ? AND t_ms = ? AND (source != 'watch' OR watch_install IS ?)
            """, arguments: [source, firstTime, watchInstall])
        let lastID = try Int64.fetchOne(db, sql: """
            SELECT id FROM point WHERE source = ? AND t_ms = ? AND (source != 'watch' OR watch_install IS ?)
            """, arguments: [source, lastTime, watchInstall])
        for row in try neighbours(lastTime, before: false) {
            let id: Int64 = row["id"]
            guard id != lastID, crosses(last.coordinate, Coordinate(latitude: row["lat"], longitude: row["lon"])) else { continue }
            try PhoneStore.markEligibleBreak(id, zones: zones, db)
            if (row["t_ms"] as Int64) == lastTime, let lastID { try PhoneStore.markEligibleBreak(lastID, zones: zones, db) }
        }
        for row in try neighbours(firstTime, before: true) {
            let id: Int64 = row["id"]
            guard id != firstID, crosses(Coordinate(latitude: row["lat"], longitude: row["lon"]), first.coordinate) else { continue }
            if let firstID { try PhoneStore.markEligibleBreak(firstID, zones: zones, db) }
            if (row["t_ms"] as Int64) == firstTime { try PhoneStore.markEligibleBreak(id, zones: zones, db) }
        }
    }
}
