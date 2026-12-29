import Foundation
import GRDB
import TrackexCore

extension PhoneStore {
    public func recoveryDeleteOwnOperations(_ id: Int64) async throws -> [String] {
        try await writer.read { db in
            try String.fetchAll(db, sql: "SELECT input_id FROM recovery_delete_own WHERE operation_id = ? ORDER BY input_id",
                                arguments: [id])
        }
    }

    /// Seal the proven list before any delete request so every retry has identical authorisation.
    public func sealRecoveryDeleteOwnOperations(_ id: Int64, ownOperations: [String]) async throws {
        try await writer.write { db in
            let sealed = try Int.fetchOne(db, sql: "SELECT own_sealed FROM recovery_delete WHERE operation_id = ?",
                                          arguments: [id])
            guard sealed == 0 else { throw StoreError.operationNotAvailable(id) }
            try db.execute(sql: "DELETE FROM recovery_delete_own WHERE operation_id = ?", arguments: [id])
            for inputID in ownOperations {
                try db.execute(sql: "INSERT INTO recovery_delete_own (operation_id, input_id) VALUES (?, ?)",
                               arguments: [id, inputID])
            }
            try db.execute(sql: "UPDATE recovery_delete SET own_sealed = 1 WHERE operation_id = ?", arguments: [id])
        }
    }

    public func recoveryDeleteOwnOperationsSealed(_ id: Int64) async throws -> Bool {
        try await writer.read { db in
            guard let sealed = try Int.fetchOne(db, sql: "SELECT own_sealed FROM recovery_delete WHERE operation_id = ?",
                                                arguments: [id]) else { throw StoreError.operationNotAvailable(id) }
            return sealed == 1
        }
    }

    static func saveRecoveryDelete(
        _ operation: Int64, recovery: HubRecoveryMutation?, hold: Bool, _ db: Database
    ) throws {
        if let recovery {
            guard let generation = Int64(exactly: recovery.position.generation),
                  let revision = Int64(exactly: recovery.position.revision) else {
                throw StoreError.operationNotAvailable(operation)
            }
            try db.execute(sql: """
                INSERT INTO recovery_delete (operation_id, receipt_id, recovery_id, generation, revision)
                VALUES (?, ?, ?, ?, ?)
                """, arguments: [operation, recovery.operationID, recovery.position.identity, generation, revision])
        } else if hold {
            try db.execute(sql: """
                UPDATE outbox_operation SET state = 'quarantined', error_code = 'history_unavailable' WHERE id = ?
                """, arguments: [operation])
        }
    }

    /// Authorises an import undo that was queued without a position, when it is first sent to a managed hub. Unlike a
    /// day or area delete it can be authorised later than it was asked for: it names only its own run's keys, so it
    /// never removes a newer point.
    public func bindImportUndo(_ id: Int64, position: HubRecoveryPosition) async throws -> HubRecoveryMutation {
        let binding = HubRecoveryMutation(position: position, operationID: UUID().uuidString)
        try await writer.write { db in
            guard try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM outbox_operation
                               WHERE id = ? AND delete_import IS NOT NULL AND state = 'in_flight')
                """, arguments: [id]) == true else { throw StoreError.operationNotAvailable(id) }
            try Self.saveRecoveryDelete(id, recovery: binding, hold: false, db)
        }
        return binding
    }

    /// The original authorised position persists with the deletion through retries and relaunches.
    public func recoveryDelete(_ id: Int64) async throws -> HubRecoveryMutation? {
        try await writer.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT receipt_id, recovery_id, generation, revision FROM recovery_delete WHERE operation_id = ?
                """, arguments: [id]) else { return nil }
            let generation: Int64 = row["generation"]
            let revision: Int64 = row["revision"]
            guard generation >= 0, revision >= 0 else { throw StoreError.operationNotAvailable(id) }
            return HubRecoveryMutation(
                position: HubRecoveryPosition(identity: row["recovery_id"], generation: UInt64(generation),
                                              revision: UInt64(revision)), operationID: row["receipt_id"])
        }
    }
}
