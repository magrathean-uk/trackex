import Foundation
import GRDB

extension PhoneStore {
    /// The batches in flight that carry a kept refusal (`holdRefusal`).
    public func refusedBatchesInFlight() async throws -> [Int64] {
        try await writer.read { db in
            // The state and kind are indexed; nearly every row is acknowledged.
            try Int64.fetchAll(db, sql: """
                SELECT id FROM outbox_operation
                WHERE state = 'in_flight' AND kind = 'batch' AND error_code IS NOT NULL
                """)
        }
    }

    /// The background task of a batch in flight is no longer listed, and its completion has not arrived. The
    /// first call for a batch still marked as handed off starts its landing window (`openLandingWindow`), which
    /// also holds a delete behind it; later calls, also after a relaunch, do not extend it. Returns when the
    /// window ends, or nil once it has passed.
    public func awaitUnreportedUpload(_ id: Int64) async throws -> Date? {
        let nowMs = clock().storeMilliseconds
        return try await writer.write { db in
            try Self.openLandingWindow(id, nowMs: nowMs, db)
            try db.execute(sql: "UPDATE outbox_operation SET handed_off = 0 WHERE id = ? AND state = 'in_flight'", arguments: [id])
            try Self.capLandingWindows(nowMs: nowMs, db)
            let end = try Int64.fetchOne(
                db, sql: "SELECT landing_until_ms FROM outbox_operation WHERE id = ? AND state = 'in_flight'", arguments: [id])
            guard let end, nowMs < end else { return nil }
            return Date(storeMilliseconds: end)
        }
    }
}
