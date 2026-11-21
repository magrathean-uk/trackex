import Foundation
import GRDB
import TrackexCore

/// Outcome transitions of outbox operations and the counts Settings shows (interface 8). Each is
/// one transaction; the `Outbox` in TrackexHubClient decides when to call them.
extension PhoneStore {
    /// One operation by id, acknowledged ones included; nil when no such operation exists.
    public func operation(_ id: Int64) async throws -> OutboxOperation? {
        try await writer.read { db in
            try Self.fetchOperations(db, where: "WHERE o.id = ?", arguments: [id]).first
        }
    }

    /// Delete operations not yet acknowledged or quarantined, oldest first.
    public func pendingDeletes() async throws -> [OutboxOperation] {
        try await writer.read { db in
            try Self.fetchOperations(
                db, where: "WHERE o.kind = 'delete' AND o.state IN ('queued', 'in_flight')", arguments: [])
        }
    }

    /// Acknowledges a queued or in-flight batch left with no points (a deletion removed them all)
    /// without an upload. Throws `operationNotAvailable` when the batch still holds a point.
    public func acknowledgeEmptyBatch(_ id: Int64) async throws {
        try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE outbox_operation SET state = 'acknowledged'
                    WHERE id = ? AND kind = 'batch' AND state IN ('queued', 'in_flight')
                      AND NOT EXISTS (SELECT 1 FROM pending_upload WHERE pending_upload.batch_id = outbox_operation.id)
                    """,
                arguments: [id])
            guard db.changesCount == 1 else { throw StoreError.operationNotAvailable(id) }
        }
    }

    /// The hub replied `{"deleted": hubDeleted}` to a delete in flight.
    public func acknowledgeDelete(_ id: Int64, hubDeleted: Int) async throws {
        let nowMs = clock().storeMilliseconds
        try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE outbox_operation SET state = 'acknowledged', hub_deleted = ?, acked_ms = ?
                    WHERE id = ? AND kind = 'delete' AND state = 'in_flight'
                    """,
                arguments: [hubDeleted, nowMs, id])
            guard db.changesCount == 1 else { throw StoreError.operationNotAvailable(id) }
        }
    }

    /// The hub refused a queued or in-flight operation as invalid. The operation and its points stay
    /// in the store (still pending upload, never deleted) and are counted in `outboxStatus()`.
    public func quarantine(_ id: Int64, errorCode: String) async throws {
        try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE outbox_operation SET state = 'quarantined', error_code = ?
                    WHERE id = ? AND state IN ('queued', 'in_flight')
                    """,
                arguments: [errorCode, id])
            guard db.changesCount == 1 else { throw StoreError.operationNotAvailable(id) }
        }
    }

    /// How many times the batches that came from one original batch may be split in all. A refused
    /// batch costs one refused request per split and each piece is then sent once, so one original
    /// batch costs at most `2 * maxSplitsPerBatch + 1` requests; with halving that isolates a bad
    /// point of 1000 in ten splits, and up to three of them. Pieces still refused after the budget is
    /// spent are quarantined whole.
    public static let maxSplitsPerBatch = 32

    /// The hub refused a queued or in-flight batch for good: its points are halved into two new queued
    /// operations and the refused one is retired (acknowledged with no points and no upload time), in
    /// one transaction. False, changing nothing, when the operation is not a batch, holds fewer than
    /// two points, or its original batch has used `maxSplits` splits; the caller then quarantines it.
    /// Points are never deleted. Both halves are new operations, so a background upload task that is
    /// still being settled for the refused one is never mistaken for theirs.
    public func splitRefusedBatch(_ id: Int64, maxSplits: Int = PhoneStore.maxSplitsPerBatch) async throws -> Bool {
        try await writer.write { db in
            guard let row = try Row.fetchOne(
                db, sql: """
                    SELECT COALESCE(root_id, id) AS root, created_ms FROM outbox_operation
                    WHERE id = ? AND kind = 'batch' AND state IN ('queued', 'in_flight')
                    """, arguments: [id])
            else { return false }
            let root: Int64 = row["root"]
            let createdMs: Int64 = row["created_ms"]
            let points = try Int64.fetchAll(
                db, sql: "SELECT point_id FROM pending_upload WHERE batch_id = ? ORDER BY point_id", arguments: [id])
            guard points.count > 1 else { return false }
            // Each split adds two operations to the root's tree and retires one.
            let tree = try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM outbox_operation WHERE id = ? OR root_id = ?", arguments: [root, root]) ?? 1
            guard (tree - 1) / 2 < maxSplits else { return false }
            let half = (points.count + 1) / 2
            for part in [points[..<half], points[half...]] {
                try db.execute(
                    sql: "INSERT INTO outbox_operation (kind, state, created_ms, root_id) VALUES ('batch', 'queued', ?, ?)",
                    arguments: [createdMs, root])
                let piece = db.lastInsertedRowID
                for point in part {
                    try db.execute(sql: "UPDATE pending_upload SET batch_id = ? WHERE point_id = ?", arguments: [piece, point])
                }
            }
            try db.execute(sql: "UPDATE outbox_operation SET state = 'acknowledged' WHERE id = ?", arguments: [id])
            return true
        }
    }

    /// Moves every quarantined operation back to queued, keeping their order, and clears their error
    /// code and split history so the next refusal is judged afresh. Returns how many moved.
    public func requeueQuarantined() async throws -> Int {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE outbox_operation SET state = 'queued', error_code = NULL, root_id = NULL WHERE state = 'quarantined'")
            return db.changesCount
        }
    }

    /// Counts for Settings, read in one transaction.
    public func outboxStatus() async throws -> OutboxStatus {
        try await writer.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT
                    (SELECT COUNT(*) FROM pending_upload) AS pending_points,
                    (SELECT COUNT(*) FROM outbox_operation WHERE state IN ('queued', 'in_flight')) AS queued,
                    (SELECT COUNT(*) FROM outbox_operation WHERE state = 'quarantined') AS quarantined,
                    (SELECT COUNT(*) FROM pending_upload p JOIN outbox_operation o ON o.id = p.batch_id
                        WHERE o.state = 'quarantined') AS quarantined_points,
                    (SELECT COUNT(*) FROM outbox_operation
                        WHERE kind = 'delete' AND state IN ('queued', 'in_flight')) AS pending_deletions,
                    (SELECT MAX(acked_ms) FROM outbox_operation) AS last_ack_ms
                """)
            guard let row else { return OutboxStatus() }
            let reasons = try String.fetchAll(db, sql: """
                SELECT error_code FROM outbox_operation WHERE state = 'quarantined' AND error_code IS NOT NULL
                GROUP BY error_code ORDER BY MIN(id)
                """)
            let lastAckMs: Int64? = row["last_ack_ms"]
            return OutboxStatus(
                pendingPoints: row["pending_points"], queuedOperations: row["queued"],
                quarantinedOperations: row["quarantined"], quarantinedPoints: row["quarantined_points"],
                pendingDeletions: row["pending_deletions"], lastUploadAt: lastAckMs.map(Date.init(storeMilliseconds:)),
                quarantineReasons: reasons)
        }
    }
}
