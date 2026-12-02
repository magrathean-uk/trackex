import Foundation
import GRDB
import TrackexCore

extension PhoneStore {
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
