import Foundation
import GRDB
import TrackexCore

/// The points a restored hub lost. A restored copy ends at the backup, but the phone keeps every point it uploaded, so
/// it can fill the hub again. Ingest ignores a key it holds and drops one that was deleted, so this can be repeated.
extension PhoneStore {
    /// `observeHubStore`, and when the mark reads as a restored hub, every stored point waits for upload again too.
    /// The points are queued before the new mark is kept: if the process ends in between, the next reply still reads
    /// as a restore. Operations go before unbatched points, so the deletions reach the hub first. Returns true when
    /// anything was queued.
    @discardableResult
    public func repairAfterRestore(_ mark: HubStoreMark, requestedAt: Date) async throws -> Bool {
        let requestedMs = requestedAt.storeMilliseconds
        // The rule of `observeHubStore`.
        let restored = try await writer.read { db -> Bool in
            guard let stored = try Row.fetchOne(
                db, sql: "SELECT instance, deletions, seen_ms FROM hub_store_mark WHERE id = 1") else { return false }
            let instance: String = stored["instance"]
            let deletions: Int64 = stored["deletions"]
            let seenMs: Int64 = stored["seen_ms"]
            return (instance != mark.instance || mark.deletions < deletions) && requestedMs > seenMs
        }
        let queued = try await restored ? queueStoredPoints() : 0
        let repaired = try await observeHubStore(mark, requestedAt: requestedAt)
        return repaired || queued > 0
    }

    /// Queues every stored point for upload again, except those a zone withdrew or covers now and those a hub with
    /// managed history took, which only that history can take again. Points already waiting stay where they are.
    /// Returns how many were added.
    @discardableResult
    public func queueStoredPoints() async throws -> Int {
        try await writer.write { db in try Self.queueStoredPoints(db) }
    }

    private static func queueStoredPoints(_ db: Database) throws -> Int {
        let before = try pendingCount(db)
        let zones = ZoneSet(circles: try GRDBZoneStore.circles(db))
        let covered = try uploadedPoints(inside: zones, db)
        for source in Set(covered.values) {
            try ZoneCoverage.markWithdrawnBreaks(source: source, start: .min, active: zones, db)
        }
        try breakAtDeletedAreas(db)
        try db.execute(sql: """
            INSERT INTO pending_upload (point_id, batch_id)
            SELECT p.id, NULL FROM point p
            WHERE p.upload_withdrawn = 0
              AND NOT EXISTS (SELECT 1 FROM pending_upload u WHERE u.point_id = p.id)
              AND NOT EXISTS (SELECT 1 FROM point_input_position a WHERE a.point_id = p.id)
            """)
        for id in covered.keys {
            try db.execute(sql: "DELETE FROM pending_upload WHERE point_id = ?", arguments: [id])
        }
        // The hub derives a break from each of these and may have lost them with the points.
        try db.execute(sql: "UPDATE watch_privacy_gap SET pending = 1 WHERE pending = 0")
        return max(0, try pendingCount(db) - before)
    }

    private static func pendingCount(_ db: Database) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_upload") ?? 0
    }

    /// The points inside a zone that have no pending upload, with their source: uploaded before the zone was saved.
    private static func uploadedPoints(inside zones: ZoneSet, _ db: Database) throws -> [Int64: String] {
        var found: [Int64: String] = [:]
        for circle in zones.circles {
            let rows = try Row.fetchCursor(db, sql: """
                SELECT p.id, p.lat, p.lon, p.source FROM point p
                WHERE p.lat BETWEEN ? AND ? AND (? OR p.lon BETWEEN ? AND ?) AND p.upload_withdrawn = 0
                  AND NOT EXISTS (SELECT 1 FROM pending_upload u WHERE u.point_id = p.id)
                """, arguments: boundingBox(of: circle))
            while let row = try rows.next() {
                let id: Int64 = row["id"]
                let source: String = row["source"]
                if zones.contains(Coordinate(latitude: row["lat"], longitude: row["lon"])) { found[id] = source }
            }
        }
        return found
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
    /// carry the breaks: one whose edge from the fix before it enters the area, both older than the deletion, starts
    /// a new line, and the ends of an edge near the rim are kept as vertices. A Watch point gets both at its upload
    /// (`PurgedWatchEdges`).
    private static func breakAtDeletedAreas(_ db: Database) throws {
        let areas = try Tombstone.fetchAll(db).compactMap { entry -> DeletedArea? in
            guard case let .area(circle) = entry.target else { return nil }
            let near = ZoneCircle(centre: circle.centre, radiusMetres: circle.radiusMetres + Contract.keepMarginMetres)
            return DeletedArea(circle: circle, near: near, cutoff: entry.deletedMs)
        }
        guard let latest = areas.map(\.cutoff).max() else { return }
        let gap = Int64(Contract.segmentGapSeconds * 1000)
        var earlier: [String: EarlierFix] = [:]
        var breaks: Set<Int64> = []
        var kept: Set<Int64> = []
        let rows = try Row.fetchCursor(db, sql: """
            SELECT id, t_ms, lat, lon, source FROM point
            WHERE t_ms < ? AND source != 'watch' AND event IS NULL AND upload_withdrawn = 0 ORDER BY t_ms
            """, arguments: [latest])
        while let row = try rows.next() {
            let fix = EarlierFix(id: row["id"], milliseconds: row["t_ms"],
                                 at: Coordinate(latitude: row["lat"], longitude: row["lon"]))
            let source: String = row["source"]
            defer { earlier[source] = fix }
            guard let previous = earlier[source], fix.milliseconds - previous.milliseconds <= gap else { continue }
            for area in areas where fix.milliseconds < area.cutoff
                && entersCircle(from: previous.at, to: fix.at, circle: area.near) {
                kept.formUnion([previous.id, fix.id])
                if entersCircle(from: previous.at, to: fix.at, circle: area.circle) { breaks.insert(fix.id) }
            }
        }
        for id in kept {
            try db.execute(sql: "UPDATE point SET keep = 1 WHERE id = ? AND keep = 0", arguments: [id])
        }
        for id in breaks.sorted() { try markBreak(id, db) }
    }
}
