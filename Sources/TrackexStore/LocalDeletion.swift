import Foundation
import GRDB
import TrackexCore

/// Local deletion by day or area (interface 8).
extension PhoneStore {
    /// In one transaction: removes every stored point that matches the target (its local day, or
    /// inside the circle) with its marker and pending-upload row, drops batches not yet sent that are
    /// left empty, appends the hub `delete` operation to the FIFO behind every earlier operation
    /// (a batch in flight finishes first) and records the permanent tombstone with `deleted_at` now.
    /// The ticket's id is the delete operation's id. An area delete first sets breaks on points held in
    /// batches and marks the ones to hold back from Send again (`AreaDeleteHolds`).
    public func deleteLocally(_ target: DeletionTarget) async throws -> DeletionTicket {
        if case .area(let circle) = target { try validateRadius(circle.radiusMetres) }
        let nowMs = clock().storeMilliseconds
        let store = self
        return try await writer.write { db in
            try Self.deleteLocally(target, nowMs: nowMs, store: store, db)
        }
    }

    /// Every tombstone, oldest first, as targets with their `deleted_at`.
    public func tombstones() async throws -> [(target: DeletionTarget, deletedAt: Date)] {
        try await writer.read { db in
            try Tombstone.fetchAll(db).map { ($0.target, Date(storeMilliseconds: $0.deletedMs)) }
        }
    }

    private static func deleteLocally(
        _ target: DeletionTarget, nowMs: Int64, store: PhoneStore, _ db: Database
    ) throws -> DeletionTicket {
        let removed: Int
        var heldBack: Set<Int64> = []
        switch target {
        case .day(let day):
            try db.execute(sql: "DELETE FROM point WHERE day = ?", arguments: [day.description])
            removed = db.changesCount
            // A day already deleted here, waiting for the hub or acknowledged by it, gets no second hub
            // delete and tombstone: nothing new was removed, so the earlier ticket stands and reports the
            // day as deleted (R1-ALERTS rounds 3 and 4). A quarantined one may be deleted again.
            if removed == 0, let earlier = try earlierDayDelete(day, db) {
                return DeletionTicket(id: DeletionID(rawValue: earlier), target: target, localDeleted: 0)
            }
        case .area(let circle):
            (removed, heldBack) = try removePoints(inside: circle, db)
        }
        try store.step(.matchingPointsDeleted)

        try db.execute(sql: """
            DELETE FROM outbox_operation
            WHERE kind = 'batch' AND state = 'queued'
              AND NOT EXISTS (SELECT 1 FROM pending_upload WHERE pending_upload.batch_id = outbox_operation.id)
            """)
        try store.step(.unsentBatchesPruned)

        let day: String?
        let circle: ZoneCircle?
        switch target {
        case .day(let d): day = d.description; circle = nil
        case .area(let c): day = nil; circle = c
        }
        try db.execute(
            sql: """
                INSERT INTO outbox_operation (kind, state, created_ms, delete_day, delete_lat, delete_lon,
                                              delete_radius_m, local_deleted)
                VALUES ('delete', 'queued', ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                nowMs, day, circle?.centre.latitude, circle?.centre.longitude, circle?.radiusMetres, removed
            ])
        let operation = db.lastInsertedRowID
        for id in heldBack {
            try db.execute(sql: "UPDATE pending_upload SET held_by = ? WHERE point_id = ?", arguments: [operation, id])
        }
        try store.step(.deleteOperationQueued)

        try db.execute(
            sql: """
                INSERT INTO tombstone (kind, day, lat, lon, radius_m, deleted_ms, operation_id)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                day == nil ? "area" : "day", day, circle?.centre.latitude, circle?.centre.longitude,
                circle?.radiusMetres, nowMs, operation
            ])
        try store.step(.tombstoneWritten)
        return DeletionTicket(id: DeletionID(rawValue: operation), target: target, localDeleted: removed)
    }

    /// The newest delete of `day` still waiting for the hub or acknowledged by it, if any.
    private static func earlierDayDelete(_ day: LocalDay, _ db: Database) throws -> Int64? {
        try Int64.fetchOne(db, sql: """
            SELECT id FROM outbox_operation
            WHERE kind = 'delete' AND delete_day = ? AND state IN ('queued', 'in_flight', 'acknowledged')
            ORDER BY id DESC LIMIT 1
            """, arguments: [day.description])
    }

    /// Removes the area's points after setting the breaks `AreaDeleteHolds` finds for points held in
    /// batches; returns how many were removed and the held points to hold back from Send again.
    private static func removePoints(inside circle: ZoneCircle, _ db: Database) throws -> (Int, Set<Int64>) {
        let ids = try pointIDs(inside: circle, db)
        var plan = AreaDeleteHolds(circle: circle, removed: Set(ids))
        try plan.run(db)
        // A point in flight that gets a break here reaches the hub before its delete-area, which sets the same one.
        for id in plan.breaks {
            try db.execute(sql: "UPDATE point SET break_before = 1 WHERE id = ?", arguments: [id])
        }
        for id in plan.gapBreaks {
            try markBreak(id, db)
        }
        for id in ids {
            try db.execute(sql: "DELETE FROM point WHERE id = ?", arguments: [id])
        }
        return (ids.count, plan.held)
    }

    /// Sets `break_before` on stored point `id` so that the hub gets it too (its ingest sets the flag on a key it
    /// already holds, hub-v1 interface 2). A point not yet sent (no batch, or a queued or quarantined one) carries
    /// it in its upload. A point in flight may have gone out without it and one already acknowledged is on the
    /// hub without it, so either is queued to be sent again on its own (no batch). Nothing changes for a point
    /// that already has the flag. Every later change goes through here, so a point with the flag and no
    /// pending-upload row has it on the hub (#84); the one exception, a break an area delete plans for a point
    /// in flight, is set on the hub by that delete-area too.
    static func markBreak(_ id: Int64, _ db: Database) throws {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT p.break_before, u.point_id IS NOT NULL AS pending, o.state FROM point p
            LEFT JOIN pending_upload u ON u.point_id = p.id LEFT JOIN outbox_operation o ON o.id = u.batch_id
            WHERE p.id = ?
            """, arguments: [id]), !(row["break_before"] as Bool)
        else { return }
        try db.execute(sql: "UPDATE point SET break_before = 1 WHERE id = ?", arguments: [id])
        if !(row["pending"] as Bool) {
            try db.execute(sql: "INSERT INTO pending_upload (point_id, batch_id) VALUES (?, NULL)", arguments: [id])
        } else if (row["state"] as String?) == OutboxOperationState.inFlight.rawValue {
            try db.execute(sql: "UPDATE pending_upload SET batch_id = NULL WHERE point_id = ?", arguments: [id])
        }
    }

    /// Whether the straight edge passes strictly inside the circle (an end inside counts), in the
    /// equirectangular projection around its centre that `ZoneSet` uses.
    static func entersCircle(from a: Coordinate, to b: Coordinate, circle: ZoneCircle) -> Bool {
        let lat0 = circle.centre.latitude * .pi / 180
        func project(_ c: Coordinate) -> (x: Double, y: Double) {
            (Contract.earthRadiusMetres * cos(lat0) * (c.longitude - circle.centre.longitude) * .pi / 180,
             Contract.earthRadiusMetres * (c.latitude - circle.centre.latitude) * .pi / 180)
        }
        let p = project(a)
        let q = project(b)
        let dx = q.x - p.x
        let dy = q.y - p.y
        let length2 = dx * dx + dy * dy
        let t = length2 > 0 ? min(max(-(p.x * dx + p.y * dy) / length2, 0), 1) : 0
        return hypot(p.x + t * dx, p.y + t * dy) < circle.radiusMetres
    }

    /// Point ids inside the circle (negative gap, as `ZoneSet`), with a bounding-box prefilter.
    private static func pointIDs(inside circle: ZoneCircle, _ db: Database) throws -> [Int64] {
        let set = ZoneSet(circles: [circle])
        let latSpan = circle.radiusMetres / Contract.earthRadiusMetres * 180 / .pi * 1.01
        let cosLat = cos(circle.centre.latitude * .pi / 180)
        // The projection uses the unwrapped difference between longitudes, which can reach 360 degrees.
        let lonSpan = cosLat > 0 ? min(360, latSpan / cosLat) : 360
        let rows = try Row.fetchAll(
            db, sql: "SELECT id, lat, lon FROM point WHERE lat BETWEEN ? AND ? AND lon BETWEEN ? AND ?",
            arguments: [
                circle.centre.latitude - latSpan, circle.centre.latitude + latSpan,
                circle.centre.longitude - lonSpan, circle.centre.longitude + lonSpan
            ])
        return rows.compactMap { row in
            set.contains(Coordinate(latitude: row["lat"], longitude: row["lon"])) ? row["id"] : nil
        }
    }
}
