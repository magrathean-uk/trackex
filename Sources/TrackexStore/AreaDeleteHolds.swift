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
///   circle, since only a break on that neighbour could stop the line and the phone cannot set it.
///   Holding one back changes its neighbours' neighbours, so this repeats until nothing changes.
///
/// Points not yet in a batch are left as they are.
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
    }

    let circle: ZoneCircle
    let removed: Set<Int64>
    private(set) var held: Set<Int64> = []
    private(set) var breaks: [Int64] = []
    private var candidates: [Int64: Candidate] = [:]
    /// Held back by an earlier delete: never sent while that holds, so never a neighbour.
    private var heldEarlier: Set<Int64> = []

    init(circle: ZoneCircle, removed: Set<Int64>) {
        self.circle = circle
        self.removed = removed
    }

    mutating func run(_ db: Database) throws {
        let rows = try Row.fetchAll(db, sql: """
            SELECT p.id, p.source, p.t_ms, p.lat, p.lon, p.break_before, u.held_by FROM point p
            JOIN pending_upload u ON u.point_id = p.id WHERE u.batch_id IS NOT NULL
            """)
        for row in rows {
            let id: Int64 = row["id"]
            if (row["held_by"] as Int64?) != nil {
                heldEarlier.insert(id)
            } else if !removed.contains(id) {
                candidates[id] = Candidate(
                    id: id, source: row["source"], tMs: row["t_ms"],
                    at: Coordinate(latitude: row["lat"], longitude: row["lon"]), breakBefore: row["break_before"])
            }
        }
        var changed = true
        while changed {
            changed = false
            for point in candidates.values where !held.contains(point.id) {
                let (next, acrossRemoved) = try neighbour(of: point, after: true, db)
                guard let next, !next.inBatch, acrossRemoved || crosses(point.at, next.at) else { continue }
                held.insert(point.id)
                changed = true
            }
        }
        for point in candidates.values where !held.contains(point.id) && !point.breakBefore {
            let (previous, acrossRemoved) = try neighbour(of: point, after: false, db)
            if acrossRemoved || previous.map({ crosses($0.at, point.at) }) == true { breaks.append(point.id) }
        }
    }

    private func crosses(_ a: Coordinate, _ b: Coordinate) -> Bool {
        PhoneStore.entersCircle(from: a, to: b, circle: circle)
    }

    /// The nearest point of the same source on one side that stays and is sent, and whether a removed
    /// point lies between. Read in pages, since a deleted area may hold a long run of points.
    private func neighbour(of point: Candidate, after: Bool, _ db: Database) throws -> (Neighbour?, Bool) {
        let sql = after
            ? "SELECT id, t_ms, lat, lon FROM point WHERE source = ? AND t_ms > ? ORDER BY t_ms LIMIT 256"
            : "SELECT id, t_ms, lat, lon FROM point WHERE source = ? AND t_ms < ? ORDER BY t_ms DESC LIMIT 256"
        var from = point.tMs
        var acrossRemoved = false
        while true {
            let rows = try Row.fetchAll(db, sql: sql, arguments: [point.source, from])
            for row in rows {
                let id: Int64 = row["id"]
                from = row["t_ms"]
                if removed.contains(id) {
                    acrossRemoved = true
                } else if !held.contains(id) && !heldEarlier.contains(id) {
                    let at = Coordinate(latitude: row["lat"], longitude: row["lon"])
                    return (Neighbour(at: at, inBatch: candidates[id] != nil), acrossRemoved)
                }
            }
            if rows.count < 256 { return (nil, acrossRemoved) }
        }
    }
}
