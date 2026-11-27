import Foundation
import GRDB

/// Whether the queue may go to the hub paired now (`PhoneStore.bindQueue(to:)`).
public enum OutboxHubState: Sendable, Hashable {
    /// The queue belongs to this hub: send as usual.
    case ready
    /// The queue holds work for a hub paired earlier: nothing is sent until the owner chooses
    /// (`PhoneStore.resolvePreviousHub(send:)`).
    case held
}

/// Work queued for a hub paired earlier, waiting for the owner's choice.
public struct PreviousHubWork: Sendable, Hashable {
    /// Points waiting for upload that were stored before the new hub was paired.
    public var points: Int
    /// Hub deletes (day, area, import undo) queued for the earlier hub; dropped whatever the owner chooses.
    public var deletes: Int

    public init(points: Int, deletes: Int) {
        self.points = points
        self.deletes = deletes
    }
}

/// The hub the outbox queue belongs to (#210, #219, #220), by the certificate pin pairing gives. Pairing the same hub
/// again keeps its pin, so the queue simply continues; a different hub holds the queue until the owner sends the
/// waiting points to it or discards them. Queued deletes for the earlier hub are dropped either way: the new hub never
/// held those points, and a delete sent there could remove the owner's newer history.
extension PhoneStore {
    /// Binds the queue to the hub paired now, called before anything is sent. A queue that has no hub yet (a fresh
    /// install, or a queue from before this rule) or holds nothing takes this one. A queue for another hub is held,
    /// with the points and operations it has now marked as the earlier hub's; pairing the earlier hub again lifts it.
    public func bindQueue(to pin: String) async throws -> OutboxHubState {
        try await writer.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT pin, held_for FROM outbox_hub WHERE id = 1") else {
                try db.execute(sql: "INSERT INTO outbox_hub (id, pin) VALUES (1, ?)", arguments: [pin])
                return .ready
            }
            let owner: String? = row["pin"]
            let heldFor: String? = row["held_for"]
            if owner == pin {
                if heldFor != nil { try Self.clearHold(db) }
                return .ready
            }
            var takesThisHub = owner == nil
            if !takesThisHub, heldFor == nil { takesThisHub = try !Self.queueHasWork(db) }
            if takesThisHub {
                try db.execute(sql: "UPDATE outbox_hub SET pin = ? WHERE id = 1", arguments: [pin])
                return .ready
            }
            if heldFor == nil {
                try db.execute(sql: """
                    UPDATE outbox_hub SET held_for = ?,
                        held_point = (SELECT COALESCE(MAX(id), 0) FROM point),
                        held_operation = (SELECT COALESCE(MAX(id), 0) FROM outbox_operation)
                    WHERE id = 1
                    """, arguments: [pin])
            } else if heldFor != pin {
                try db.execute(sql: "UPDATE outbox_hub SET held_for = ? WHERE id = 1", arguments: [pin])
            }
            return .held
        }
    }

    /// What waits for the owner's choice; nil when the queue is not held.
    public func previousHubWork() async throws -> PreviousHubWork? {
        try await writer.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT held_point, held_operation FROM outbox_hub WHERE id = 1 AND held_for IS NOT NULL
                """) else { return nil }
            let point: Int64 = row["held_point"] ?? 0
            let operation: Int64 = row["held_operation"] ?? 0
            let points = try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM pending_upload WHERE point_id <= ?", arguments: [point]) ?? 0
            let deletes = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM outbox_operation
                WHERE kind = 'delete' AND id <= ? AND state IN ('queued', 'in_flight', 'quarantined')
                """, arguments: [operation]) ?? 0
            return PreviousHubWork(points: points, deletes: deletes)
        }
    }

    /// The owner's choice for a held queue, in one transaction: the earlier hub's queued deletes are dropped (their
    /// local tombstones stay); its waiting points go to the hub paired now (`send`) or leave the queue for good. Points
    /// stored after the new pairing are kept either way. Nothing happens when the queue is not held.
    public func resolvePreviousHub(send: Bool) async throws {
        try await writer.write { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT held_for, held_point, held_operation FROM outbox_hub WHERE id = 1 AND held_for IS NOT NULL
                """) else { return }
            let heldFor: String = row["held_for"]
            let point: Int64 = row["held_point"] ?? 0
            let operation: Int64 = row["held_operation"] ?? 0
            let deletes = "kind = 'delete' AND id <= ? AND state IN ('queued', 'in_flight', 'quarantined')"
            try db.execute(
                sql: "UPDATE pending_upload SET held_by = NULL WHERE held_by IN (SELECT id FROM outbox_operation WHERE \(deletes))",
                arguments: [operation])
            try db.execute(sql: "DELETE FROM outbox_operation WHERE \(deletes)", arguments: [operation])
            if !send {
                try db.execute(sql: "DELETE FROM pending_upload WHERE point_id <= ?", arguments: [point])
                try db.execute(sql: """
                    UPDATE outbox_operation SET state = 'acknowledged', error_code = NULL
                    WHERE kind = 'batch' AND state != 'acknowledged'
                      AND NOT EXISTS (SELECT 1 FROM pending_upload WHERE pending_upload.batch_id = outbox_operation.id)
                    """)
            }
            try db.execute(sql: "UPDATE outbox_hub SET pin = ? WHERE id = 1", arguments: [heldFor])
            try Self.clearHold(db)
        }
    }

    private static func clearHold(_ db: Database) throws {
        try db.execute(sql: "UPDATE outbox_hub SET held_for = NULL, held_point = NULL, held_operation = NULL WHERE id = 1")
    }

    private static func queueHasWork(_ db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM pending_upload)
                OR EXISTS (SELECT 1 FROM outbox_operation WHERE state IN ('queued', 'in_flight', 'quarantined'))
            """) ?? false
    }
}
