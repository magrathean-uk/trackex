import GRDB
import TrackexCore

/// Setting a break so that the hub gets it. Every change of `break_before` on a stored point goes through `setBreak`,
/// and every request for one through `markRouteBreak`, which decides which points may take it.
extension PhoneStore {
    /// The break a route asks for on stored point `id` (`markRouteBreak`), under the stored zones.
    @discardableResult
    static func markBreak(_ id: Int64, _ db: Database) throws -> Int64? {
        try markRouteBreak(id, zones: ZoneSet(circles: try GRDBZoneStore.circles(db)), db)
    }

    /// The same for the Watch delivery paths, which keep the debt of a hidden point with nothing after it themselves
    /// (`takeBreaks`).
    static func markEligibleBreak(_ id: Int64, zones: ZoneSet, _ db: Database) throws {
        try markRouteBreak(id, zones: zones, db, callerOwesHidden: true)
    }

    /// Sets `break_before` on stored point `id` so that the hub gets it too (its ingest sets the flag on a key it
    /// already holds, hub-v1 interface 2). The caller has judged that the point may be sent (`markRouteBreak`). A point
    /// not yet sent (no batch, or a queued or quarantined one) carries it in its upload. A point in flight may have
    /// gone out without it (once handed off) and one already acknowledged is on the hub without it, so either is queued
    /// to be sent again. Nothing changes for a point that already has the flag. A point with the flag and no
    /// pending-upload row has had it acknowledged by the hub in an upload that carried it (#84).
    ///
    /// A point in flight that an area delete holds back (by a delete not refused) was judged as reaching
    /// the hub before that delete, so it is never left for `formBatch` (which skips held rows): it goes again in a
    /// batch of its own in the in-flight batch's place in the FIFO, ahead of the delete. Should that batch be
    /// refused, the hold keeps it out of Send again once the hub may have run the delete.
    static func setBreak(_ id: Int64, _ db: Database) throws {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT p.break_before, u.point_id IS NOT NULL AS pending, o.state, o.created_ms,
                   COALESCE(o.order_key, o.id) AS place,
                   \(heldByDelete(point: "p.id", excludingStates: "'quarantined'")) AS held
            FROM point p
            LEFT JOIN pending_upload u ON u.point_id = p.id LEFT JOIN outbox_operation o ON o.id = u.batch_id
            WHERE p.id = ?
            """, arguments: [id]), !(row["break_before"] as Bool)
        else { return }
        try db.execute(sql: "UPDATE point SET break_before = 1 WHERE id = ?", arguments: [id])
        if !(row["pending"] as Bool) {
            try db.execute(sql: "INSERT INTO pending_upload (point_id, batch_id) VALUES (?, NULL)", arguments: [id])
        } else if (row["state"] as String?) == OutboxOperationState.inFlight.rawValue {
            var batch: Int64?
            if row["held"] as Bool {
                try db.execute(
                    sql: "INSERT INTO outbox_operation (kind, state, created_ms, order_key) VALUES ('batch', 'queued', ?, ?)",
                    arguments: [row["created_ms"] as Int64, row["place"] as Int64])
                batch = db.lastInsertedRowID
            }
            try db.execute(sql: "UPDATE pending_upload SET batch_id = ? WHERE point_id = ?", arguments: [batch, id])
        }
    }
}
