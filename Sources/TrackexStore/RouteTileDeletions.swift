import Foundation
import GRDB
import TrackexCore

extension PhoneStore {
    /// The deletion state the route tile cache follows (`RouteTileDeletionState`). The fingerprint counts
    /// tombstones, the hub deletes of import undos and acknowledged delete operations, so it moves when a day or
    /// area is deleted, an import is undone, or the hub confirms either. Unconfirmed means a day or area tombstone
    /// whose operation is not acknowledged (queued, in flight, quarantined or gone missing), or an import undo's
    /// operation that is not acknowledged and still has undone keys, or gets them while the undo is still removing its
    /// points block by block (`undoImport`). Undone keys are kept for good, so the undos are
    /// asked for through their operations, one for each 1000 keys, and the keys are never read through.
    /// An area counts too: tiles carry no times, so the map cannot cut out only what was recorded before the
    /// deletion (`PurgedArea`, #75); it draws from the loaded tracks until the hub has removed the points.
    public func routeTileDeletionState() async throws -> RouteTileDeletionState {
        try await writer.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT
                    (SELECT COUNT(*) FROM tombstone) AS tombstones,
                    (SELECT IFNULL(MAX(id), 0) FROM tombstone) AS last_tombstone,
                    (SELECT COUNT(*) FROM outbox_operation WHERE delete_import IS NOT NULL) AS undone,
                    (SELECT IFNULL(MAX(operation_id), 0) FROM undone_key) AS last_undo,
                    (SELECT COUNT(*) FROM outbox_operation WHERE kind = 'delete' AND state = 'acknowledged') AS acked,
                    EXISTS (
                        SELECT 1 FROM tombstone t LEFT JOIN outbox_operation o ON o.id = t.operation_id
                        WHERE o.state IS NULL OR o.state != 'acknowledged'
                    ) OR EXISTS (
                        SELECT 1 FROM outbox_operation o WHERE o.delete_import IS NOT NULL AND o.state != 'acknowledged'
                          AND (EXISTS (SELECT 1 FROM undone_key k WHERE k.operation_id = o.id)
                               OR EXISTS (SELECT 1 FROM import_run r WHERE r.id = o.delete_import AND r.undo_next_ms IS NOT NULL))
                    ) AS unconfirmed
                """)
            guard let row else { return RouteTileDeletionState(fingerprint: "", hasUnconfirmed: true) }
            let parts: [Int64] = [row["tombstones"], row["last_tombstone"], row["undone"], row["last_undo"], row["acked"]]
            return RouteTileDeletionState(
                fingerprint: parts.map(String.init).joined(separator: ":"), hasUnconfirmed: row["unconfirmed"])
        }
    }
}
