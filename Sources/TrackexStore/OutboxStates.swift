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

    /// The head of the FIFO: the first of `operations()` that is queued or in flight, read on its own so that a
    /// drain step costs one row whatever waits behind it or is held in quarantine. Nil when nothing can be sent.
    /// `markInFlight` still checks the claim, since "Send again" can put an earlier batch back after this read.
    public func nextSendableOperation() async throws -> OutboxOperation? {
        try await writer.read { db in
            try Self.fetchOperations(db, where: """
                WHERE o.id = (SELECT id FROM outbox_operation WHERE state IN ('queued', 'in_flight')
                    ORDER BY COALESCE(order_key, id), id LIMIT 1)
                """, arguments: []).first
        }
    }

    /// Delete operations not yet acknowledged or quarantined, oldest first.
    public func pendingDeletes() async throws -> [OutboxOperation] {
        try await writer.read { db in
            try Self.fetchOperations(
                db, where: "WHERE o.kind = 'delete' AND o.state IN ('queued', 'in_flight')", arguments: [])
        }
    }

    /// Until when an upload ahead of this delete may still land; nil once none can (round 3). The outbox reads it
    /// before sending the delete or an import undo and holds the operation until then, also after a relaunch, since
    /// the times are stored: a reply to a delete sent after it can only come after every such upload could land.
    public func landingDeadline(beforeDelete id: Int64) async throws -> Date? {
        let nowMs = clock().storeMilliseconds
        return try await writer.write { db in
            try Self.openLegacyWindows(nowMs: nowMs, db)
            try Self.capLandingWindows(nowMs: nowMs, db)
            guard let landing = try Self.landingUntil(beforeDelete: id, nowMs: nowMs, db), nowMs < landing else { return nil }
            return Date(storeMilliseconds: landing)
        }
    }

    /// The latest time that a batch ahead of delete `id` in the FIFO can still land, or nil when none can. A batch
    /// whose upload task is still to be cancelled counts as a whole window from now: its window has not started.
    /// Only those batches and the windows ending after `nowMs` are searched, never the ended ones (#86). Call after
    /// `openLegacyWindows`: the -1 it replaces is in neither search.
    private static func landingUntil(beforeDelete id: Int64, nowMs: Int64, _ db: Database) throws -> Int64? {
        // Two searches, since SQLite does not take one partial index for an OR of the two ranges without statistics.
        let ahead = """
            FROM outbox_operation d, outbox_operation b INDEXED BY \(Schema.landingIndex)
            WHERE d.id = ? AND b.kind = 'batch'
              AND (COALESCE(b.order_key, b.id) < COALESCE(d.order_key, d.id)
                   OR (COALESCE(b.order_key, b.id) = COALESCE(d.order_key, d.id) AND b.id < d.id))
            """
        return try Int64.fetchOne(db, sql: """
            SELECT MAX(until) FROM (
                SELECT ? AS until \(ahead) AND b.landing_until_ms = ?
                UNION ALL
                SELECT b.landing_until_ms \(ahead) AND b.landing_until_ms > ?
            )
            """, arguments: [nowMs + Int64(landingWindow * 1000), id, cancellationPending, id, nowMs])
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

    /// The hub replied `{"deleted": hubDeleted}` to a delete in flight. The delete is confirmed only when every
    /// request sent for a batch ahead of it has settled (#91): a request whose transport ended unconfirmed may still
    /// land until its batch's `landing_until_ms`, and would put back points the delete removed. A reply before then
    /// leaves the delete in flight, its count kept, and returns when to send it again; nil when it is acknowledged.
    /// Only batches ahead of it count: a batch formed after the delete carries no point in its scope. The `kept` of
    /// an import undo is the last reply's, since a resend names the same keys again.
    @discardableResult
    public func acknowledgeDelete(_ id: Int64, hubDeleted: Int, hubKept: Int? = nil) async throws -> Date? {
        let nowMs = clock().storeMilliseconds
        return try await writer.write { db in
            try Self.openLegacyWindows(nowMs: nowMs, db)
            try Self.capLandingWindows(nowMs: nowMs, db)
            if let landing = try Self.landingUntil(beforeDelete: id, nowMs: nowMs, db), nowMs < landing {
                try db.execute(
                    sql: """
                        UPDATE outbox_operation SET hub_deleted = COALESCE(hub_deleted, 0) + ?, hub_kept = ?
                        WHERE id = ? AND kind = 'delete' AND state = 'in_flight'
                        """,
                    arguments: [hubDeleted, hubKept, id])
                guard db.changesCount == 1 else { throw StoreError.operationNotAvailable(id) }
                return Date(storeMilliseconds: landing)
            }
            try db.execute(
                sql: """
                    UPDATE outbox_operation
                    SET state = 'acknowledged', hub_deleted = COALESCE(hub_deleted, 0) + ?, hub_kept = ?, acked_ms = ?
                    WHERE id = ? AND kind = 'delete' AND state = 'in_flight'
                    """,
                arguments: [hubDeleted, hubKept, nowMs, id])
            guard db.changesCount == 1 else { throw StoreError.operationNotAvailable(id) }
            try Self.settleRefusedDeletes(coveredBy: id, db)
            return nil
        }
    }

    /// An earlier delete of the same target that the hub refused is done once a later one is acknowledged: its
    /// tombstone follows the acknowledged operation and the refused one is retired (acknowledged with no time), so
    /// neither counts as unconfirmed or held any more. An area delete that still holds points keeps its state, since
    /// its holds would take effect if it stopped being refused. A delete covers only what lies before its cutoff.
    private static func settleRefusedDeletes(coveredBy id: Int64, _ db: Database) throws {
        let refused = try Row.fetchAll(db, sql: """
            SELECT t.id AS tombstone_id, q.id AS operation_id
            FROM outbox_operation d JOIN tombstone n ON n.operation_id = d.id
            JOIN tombstone t ON t.id < n.id AND t.kind = n.kind AND t.day IS n.day
                AND t.lat IS n.lat AND t.lon IS n.lon AND t.radius_m IS n.radius_m
            JOIN outbox_operation q ON q.id = t.operation_id AND q.state = 'quarantined'
            WHERE d.id = ? AND (d.resend_before_ms IS NULL OR t.deleted_ms <= d.resend_before_ms)
            """, arguments: [id])
        for row in refused {
            try db.execute(sql: "UPDATE tombstone SET operation_id = ? WHERE id = ?",
                           arguments: [id, row["tombstone_id"] as Int64])
            try db.execute(sql: """
                UPDATE outbox_operation SET state = 'acknowledged', error_code = NULL
                WHERE id = ? AND NOT EXISTS (SELECT 1 FROM area_delete_hold WHERE operation_id = outbox_operation.id)
                """, arguments: [row["operation_id"] as Int64])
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

    /// A stale background task's batch was refused when sent in process, but the task itself may still
    /// land: the refusal's code is kept on the batch, which stays in flight until that task reports.
    /// The code is not a quarantine reason (only quarantined operations' codes are shown).
    public func holdRefusal(_ id: Int64, errorCode: String) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE outbox_operation SET error_code = ? WHERE id = ? AND kind = 'batch' AND state = 'in_flight'",
                arguments: [errorCode, id])
            guard db.changesCount == 1 else { throw StoreError.operationNotAvailable(id) }
        }
    }

    /// Counts one refusal-class reply without the task's own pin proof for a batch in flight and
    /// returns how many that batch has had. Kept in the store, so a relaunch does not reset it.
    public func countUnverifiedRefusal(_ id: Int64) async throws -> Int {
        try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE outbox_operation SET unverified_count = unverified_count + 1
                    WHERE id = ? AND kind = 'batch' AND state = 'in_flight'
                    """,
                arguments: [id])
            guard db.changesCount == 1 else { throw StoreError.operationNotAvailable(id) }
            return try Int.fetchOne(db, sql: "SELECT unverified_count FROM outbox_operation WHERE id = ?", arguments: [id]) ?? 0
        }
    }

    /// How many times the batches that came from one original batch may be split in all. Every split
    /// follows one refused request and every piece ends with one more (acknowledged or held), so at most
    /// `2 * maxSplitsPerBatch + 1` outcomes decide one original batch. Through a background uploader a
    /// piece may first have two refusal-class replies without pin proof (the third decides), and a
    /// decision may take two requests (a task and its in-process rescue or resend), so at most
    /// `4 * (2 * maxSplitsPerBatch + 1)` = 260 requests that the hub answers carry its points; replies
    /// that only mean "not now" (no reply, 5xx, 401, 408, 425, 429) back off and are outside the bound.
    /// Halving isolates a bad point of 1000 in ten splits, and up to three of them.
    /// Pieces still refused after the budget is spent are quarantined whole.
    public static let maxSplitsPerBatch = 32

    /// The hub refused a queued or in-flight batch for good: its points are halved into two new queued
    /// operations and the refused one is retired (acknowledged with no points and no upload time), in
    /// one transaction. False, changing nothing, when the operation is not a batch, holds fewer than
    /// two points, or its original batch has made `maxSplits` splits; the caller then quarantines it.
    /// Points are never deleted. Both halves take the refused batch's place in the FIFO, so anything
    /// queued after it (a delete) still runs after them. The splits are counted on the original batch
    /// and never refunded, also when a deletion prunes a piece. Both halves are new operations, so a
    /// background upload task that is still being settled for the refused one is never mistaken for theirs.
    public func splitRefusedBatch(_ id: Int64, maxSplits: Int = PhoneStore.maxSplitsPerBatch) async throws -> Bool {
        try await writer.write { db in
            guard let row = try Row.fetchOne(
                db, sql: """
                    SELECT COALESCE(root_id, id) AS root, COALESCE(order_key, id) AS place, created_ms
                    FROM outbox_operation WHERE id = ? AND kind = 'batch' AND state IN ('queued', 'in_flight')
                    """, arguments: [id])
            else { return false }
            let root: Int64 = row["root"]
            let place: Int64 = row["place"]
            let createdMs: Int64 = row["created_ms"]
            let points = try Int64.fetchAll(
                db, sql: "SELECT point_id FROM pending_upload WHERE batch_id = ? ORDER BY point_id", arguments: [id])
            guard points.count > 1 else { return false }
            // A root that is gone cannot hold the count, so it gets no further splits.
            guard let made = try Int.fetchOne(
                db, sql: "SELECT split_count FROM outbox_operation WHERE id = ?", arguments: [root]),
                made < maxSplits
            else { return false }
            try db.execute(sql: "UPDATE outbox_operation SET split_count = split_count + 1 WHERE id = ?", arguments: [root])
            let half = (points.count + 1) / 2
            for part in [points[..<half], points[half...]] {
                let piece = try Self.insertBatch(db, createdMs: createdMs, place: place, root: root)
                try Self.assign(part, toBatch: piece, db)
            }
            try db.execute(sql: "UPDATE outbox_operation SET state = 'acknowledged' WHERE id = ?", arguments: [id])
            return true
        }
    }

    /// "Send again": every quarantined batch is replaced by a new queued batch with the same points in
    /// its place in the FIFO, with no error code and a fresh split budget; the quarantined one is retired
    /// (acknowledged with no points and no upload time). A new id means a background completion still
    /// being settled for the old one is never taken for the new send. Quarantined day and area deletes stay held
    /// with their reason: a hub without a store mark takes no time cutoff, so a late replay could delete newer points,
    /// and a hub with one refused this very request. A refused
    /// import undo names only its own run's keys, so it is queued again.
    /// Points a later area delete holds back (`AreaDeleteHolds`) stay in the quarantined batch with the
    /// reason `deletedAreaCode` once the hub may have run that delete (it is no longer queued or held).
    /// Returns how many batches and import undos moved.
    public func requeueQuarantined() async throws -> Int {
        try await writer.write { db in
            var moved = try Self.requeueImportUndos(.quarantined, db)
            let held = try Row.fetchAll(db, sql: """
                SELECT id, COALESCE(order_key, id) AS place, created_ms FROM outbox_operation
                WHERE state = 'quarantined' AND kind = 'batch' ORDER BY COALESCE(order_key, id), id
                """)
            for row in held {
                let old: Int64 = row["id"]
                let counts = try Row.fetchOne(db, sql: """
                    SELECT COUNT(*) AS total, COALESCE(SUM(\(Self.heldBackByDelete)), 0) AS kept
                    FROM pending_upload WHERE batch_id = ?
                    """, arguments: [old])
                let total: Int = counts?["total"] ?? 0
                let kept: Int = counts?["kept"] ?? 0
                if kept == 0 || kept < total {
                    let batch = try Self.insertBatch(db, createdMs: row["created_ms"], place: row["place"], root: nil)
                    try db.execute(
                        sql: "UPDATE pending_upload SET batch_id = ? WHERE batch_id = ? AND NOT (\(Self.heldBackByDelete))",
                        arguments: [batch, old])
                    moved += 1
                }
                if kept > 0 {
                    try db.execute(
                        sql: "UPDATE outbox_operation SET error_code = ? WHERE id = ?", arguments: [Self.deletedAreaCode, old])
                } else {
                    try db.execute(
                        sql: "UPDATE outbox_operation SET state = 'acknowledged', error_code = NULL WHERE id = ?", arguments: [old])
                }
            }
            return moved
        }
    }

    /// The quarantine reason of points held back by a later area delete.
    public static let deletedAreaCode = OutboxStatus.deletedAreaCode

    /// A `pending_upload` row held back by an area delete the hub may have run.
    private static let heldBackByDelete = heldByDelete(
        point: "pending_upload.point_id", excludingStates: "'queued', 'quarantined'")

    private static func insertBatch(_ db: Database, createdMs: Int64, place: Int64, root: Int64?) throws -> Int64 {
        try db.execute(
            sql: "INSERT INTO outbox_operation (kind, state, created_ms, order_key, root_id) VALUES ('batch', 'queued', ?, ?, ?)",
            arguments: [createdMs, place, root])
        return db.lastInsertedRowID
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
                    (SELECT COUNT(*) FROM pending_upload p JOIN outbox_operation o ON o.id = p.batch_id
                        WHERE o.state = 'quarantined' AND o.error_code = ?) AS deleted_area_points,
                    (SELECT COUNT(*) FROM outbox_operation
                        WHERE state = 'quarantined' AND delete_import IS NOT NULL) AS quarantined_undos,
                    (SELECT COUNT(*) FROM outbox_operation
                        WHERE kind = 'delete' AND state IN ('queued', 'in_flight')) AS pending_deletions,
                    (SELECT MAX(acked_ms) FROM outbox_operation WHERE kind = 'batch') AS last_ack_ms,
                    (SELECT MAX(acked_ms) FROM outbox_operation WHERE kind = 'delete') AS last_delete_ack_ms
                """, arguments: [Self.deletedAreaCode])
            guard let row else { return OutboxStatus() }
            let reasons = try String.fetchAll(db, sql: """
                SELECT error_code FROM outbox_operation WHERE state = 'quarantined' AND error_code IS NOT NULL
                GROUP BY error_code ORDER BY MIN(id)
                """)
            // A deletion's acknowledgement is not a point upload (#287); it has its own time.
            let lastAckMs: Int64? = row["last_ack_ms"]
            let lastDeleteAckMs: Int64? = row["last_delete_ack_ms"]
            return OutboxStatus(
                pendingPoints: row["pending_points"], queuedOperations: row["queued"],
                quarantinedOperations: row["quarantined"], quarantinedPoints: row["quarantined_points"],
                pendingDeletions: row["pending_deletions"], lastUploadAt: lastAckMs.map(Date.init(storeMilliseconds:)),
                lastDeletionAcknowledgedAt: lastDeleteAckMs.map(Date.init(storeMilliseconds:)), quarantineReasons: reasons,
                deletedAreaPoints: row["deleted_area_points"], quarantinedUndos: row["quarantined_undos"])
        }
    }
}
