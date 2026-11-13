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
            let lastAckMs: Int64? = row["last_ack_ms"]
            return OutboxStatus(
                pendingPoints: row["pending_points"], queuedOperations: row["queued"],
                quarantinedOperations: row["quarantined"], quarantinedPoints: row["quarantined_points"],
                pendingDeletions: row["pending_deletions"], lastUploadAt: lastAckMs.map(Date.init(storeMilliseconds:)))
        }
    }
}
