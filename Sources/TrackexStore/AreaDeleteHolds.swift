import Foundation
import GRDB
import TrackexCore

/// What a local area delete does to points held in batches (queued, in flight or quarantined), worked
/// out before the area's points are removed. The hub's delete-area marks only the points it holds when
/// it runs (hub-v1 interface 5), so a held point sent again after it must not draw a line through the
/// area. Neighbours are taken in the sequence the hub will have once the delete ran: the point's source
/// in time order without the removed points and without points held back.
///
/// - `breaks`: a held point gets `break_before` when a removed point lies between it and its previous
///   neighbour, or the edge from that neighbour passes inside the circle; Overland carries the flag.
/// - `held`: a held point whose next neighbour is not in a batch (already on the hub, or pending) is held
///   back from Send again when a removed point lies between them or the edge to it passes inside the
///   circle, since only a break on that neighbour could stop the line. A neighbour already on the hub with
///   `break_before` that reached it (the flag and no pending-upload row, `PhoneStore.markBreak`) stops the line,
///   so it holds nothing back (#84). A point depends on the next survivor, so each source is processed newest first.
/// - `gapBreaks`: a removed point that never reached the hub (not in a batch, or in a queued or quarantined
///   one) leaves a gap the hub's delete-area cannot see, so the next point of its source that stays and is not
///   in a batch gets `break_before` here (#26); one already on the hub is sent again with it (`markBreak`).
///
/// Each delete judges the route independently, including points held by another delete. Its
/// holds are stored separately, so a refusal cannot release a different effective delete's hold.
struct AreaDeleteHolds {
    private struct Candidate {
        let id: Int64
        let source: String
        let tMs: Int64
        let at: Coordinate
        let breakBefore: Bool
    }

    private struct Neighbour {
        let at: Coordinate
        let inBatch: Bool
        /// On the hub with `break_before` (no pending-upload row), so no line reaches it.
        let brokenOnHub: Bool
    }

    let circle: ZoneCircle
    let removed: Set<Int64>
    private(set) var held: Set<Int64> = []
    private(set) var removedGapHolds: Set<Int64> = []
    private(set) var breaks: [Int64] = []
    private(set) var gapBreaks: [Int64] = []
    private var candidates: [Int64: Candidate] = [:]

    init(circle: ZoneCircle, removed: Set<Int64>) {
        self.circle = circle
        self.removed = removed
    }

    mutating func run(_ db: Database) throws {
        // Without the index hint SQLite can scan every pending row to find the batched rows.
        let rows = try Row.fetchCursor(db, sql: """
            SELECT p.id, p.source, p.t_ms, p.lat, p.lon, p.break_before, b.state AS batch_state
            FROM pending_upload u INDEXED BY pending_upload_batch JOIN point p ON p.id = u.point_id
            LEFT JOIN outbox_operation b ON b.id = u.batch_id
            WHERE u.batch_id IS NOT NULL
            """)
        var unsentRemoved = try removedUnbatched(db)
        while let row = try rows.next() {
            let id: Int64 = row["id"]
            let batchState: String? = row["batch_state"]
            if removed.contains(id) {
                if batchState == nil || batchState == "queued" || batchState == "quarantined" {
                    unsentRemoved.append((row["source"], row["t_ms"]))
                }
            } else {
                candidates[id] = Candidate(
                    id: id, source: row["source"], tMs: row["t_ms"],
                    at: Coordinate(latitude: row["lat"], longitude: row["lon"]), breakBefore: row["break_before"])
            }
        }
        try planHolds(db)
        try planBreaks(db)
        try planGapBreaks(unsentRemoved, db)
    }

    private func removedUnbatched(_ db: Database) throws -> [(source: String, tMs: Int64)] {
        let ids = Array(removed)
        var result: [(source: String, tMs: Int64)] = []
        for start in stride(from: 0, to: ids.count, by: 256) {
            let batch = ids[start..<min(start + 256, ids.count)]
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let rows = try Row.fetchAll(db, sql: """
                SELECT p.source, p.t_ms FROM pending_upload u NOT INDEXED JOIN point p ON p.id = u.point_id
                WHERE u.point_id IN (\(placeholders)) AND u.batch_id IS NULL
                """, arguments: StatementArguments(batch))
            result += rows.map { ($0["source"], $0["t_ms"]) }
        }
        return result
    }

    // A hold depends only on later points of the same source. Visit those first and
    // reuse the resolved suffix once the next candidate timestamp is exhausted.
    private mutating func planHolds(_ db: Database) throws {
        for group in Dictionary(grouping: candidates.values, by: \.source).values {
            var boundary: Int64?
            var suffix: (Neighbour?, Bool) = (nil, false)
            for point in group.sorted(by: { $0.tMs > $1.tMs }) {
                if boundary != point.tMs {
                    let interval = try neighbour(of: point, after: true, through: boundary, db)
                    suffix = interval.0 == nil ? (suffix.0, interval.1 || suffix.1) : interval
                    boundary = point.tMs
                }
                let (next, acrossRemoved) = suffix
                guard let next, !next.inBatch, !next.brokenOnHub else { continue }
                let removedGap = acrossRemoved ? true : try overlapsEarlierRemovedGap(point.id, db)
                guard removedGap || crosses(point.at, next.at) else { continue }
                held.insert(point.id)
                // An inherited hold must not extend evidence through a chain of overlaps.
                if acrossRemoved { removedGapHolds.insert(point.id) }
            }
        }
    }

    /// An earlier local purge may have removed the only evidence of the detour even if the hub refused it.
    /// Keep its already-held historical point covered when the two areas overlap. The removed fix stays erased.
    private func overlapsEarlierRemovedGap(_ id: Int64, _ db: Database) throws -> Bool {
        let rows = try Row.fetchAll(db, sql: """
            SELECT d.delete_lat, d.delete_lon, d.delete_radius_m FROM area_delete_hold h
            JOIN outbox_operation d ON d.id = h.operation_id
            WHERE h.point_id = ? AND h.removed_gap = 1 AND d.delete_radius_m IS NOT NULL
            """, arguments: [id])
        return rows.contains { row in
            let earlier = Coordinate(latitude: row["delete_lat"], longitude: row["delete_lon"])
            let radius: Double = row["delete_radius_m"]
            let separation = min(ZoneGeometry.distance(from: circle.centre, to: earlier),
                                 ZoneGeometry.distance(from: earlier, to: circle.centre))
            return separation <= radius + circle.radiusMetres
        }
    }

    private mutating func planBreaks(_ db: Database) throws {
        for point in candidates.values where !held.contains(point.id) && !point.breakBefore {
            let (previous, acrossRemoved) = try neighbour(of: point, after: false, db)
            if acrossRemoved || previous.map({ crosses($0.at, point.at) }) == true { breaks.append(point.id) }
        }
    }

    private mutating func planGapBreaks(_ unsentRemoved: [(source: String, tMs: Int64)], _ db: Database) throws {
        // Sorted, so a run of removed points shares the successor found for its first one.
        var last: (source: String, tMs: Int64)?
        for gap in unsentRemoved.sorted(by: { ($0.source, $0.tMs) < ($1.source, $1.tMs) }) {
            if let last, last.source == gap.source, gap.tMs < last.tMs { continue }
            guard let next = try firstStaying(after: gap.tMs, source: gap.source, db) else {
                last = (gap.source, .max)
                continue
            }
            last = (gap.source, next.tMs)
            if candidates[next.id] == nil { gapBreaks.append(next.id) }
        }
    }

    /// The first point of `source` after `tMs` that this delete does not remove.
    private func firstStaying(after tMs: Int64, source: String, _ db: Database) throws -> (id: Int64, tMs: Int64)? {
        let rows = try Row.fetchCursor(
            db, sql: "SELECT id, t_ms FROM point WHERE source = ? AND t_ms > ? ORDER BY t_ms",
            arguments: [source, tMs])
        while let row = try rows.next() {
            let id: Int64 = row["id"]
            if !removed.contains(id) { return (id, row["t_ms"]) }
        }
        return nil
    }

    private func crosses(_ a: Coordinate, _ b: Coordinate) -> Bool {
        PhoneStore.entersCircle(from: a, to: b, circle: circle)
    }

    /// The nearest point that stays and is sent. Use a cursor so a long removed run
    /// cannot skip equal-time Watch installs at a page boundary.
    private func neighbour(
        of point: Candidate, after: Bool, through boundary: Int64? = nil, _ db: Database
    ) throws -> (Neighbour?, Bool) {
        let sql = after
            ? "SELECT id, lat, lon, break_before FROM point WHERE source = ? AND t_ms > ? AND t_ms <= ? ORDER BY t_ms"
            : "SELECT id, lat, lon, break_before FROM point WHERE source = ? AND t_ms < ? ORDER BY t_ms DESC"
        let args: StatementArguments = after ? [point.source, point.tMs, boundary ?? Int64.max] : [point.source, point.tMs]
        let rows = try Row.fetchCursor(db, sql: sql, arguments: args)
        var acrossRemoved = false
        while let row = try rows.next() {
            let id: Int64 = row["id"]
            if removed.contains(id) {
                acrossRemoved = true
            } else if !held.contains(id) {
                let at = Coordinate(latitude: row["lat"], longitude: row["lon"])
                let pending = try Bool.fetchOne(
                    db, sql: "SELECT EXISTS (SELECT 1 FROM pending_upload WHERE point_id = ?)", arguments: [id]) ?? false
                let brokenOnHub = !pending && (row["break_before"] as Bool)
                return (Neighbour(at: at, inBatch: candidates[id] != nil, brokenOnHub: brokenOnHub), acrossRemoved)
            }
        }
        return (nil, acrossRemoved)
    }
}
