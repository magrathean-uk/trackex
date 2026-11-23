import Foundation
import GRDB
import TrackexCore

extension PhoneStore {
    /// The deletion state the route tile cache follows (`RouteTileDeletionState`). The fingerprint counts
    /// tombstones, undone keys and acknowledged delete operations, so it moves when a day or area is
    /// deleted, an import is undone, or the hub confirms either. Unconfirmed means a day tombstone or an
    /// undone key whose operation is not acknowledged (queued, in flight, quarantined or gone missing);
    /// area deletions do not count, because the map clips their circles out of tiles too.
    public func routeTileDeletionState() async throws -> RouteTileDeletionState {
        try await writer.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT
                    (SELECT COUNT(*) FROM tombstone) AS tombstones,
                    (SELECT IFNULL(MAX(id), 0) FROM tombstone) AS last_tombstone,
                    (SELECT COUNT(*) FROM undone_key) AS undone,
                    (SELECT IFNULL(MAX(operation_id), 0) FROM undone_key) AS last_undo,
                    (SELECT COUNT(*) FROM outbox_operation WHERE kind = 'delete' AND state = 'acknowledged') AS acked,
                    EXISTS (
                        SELECT 1 FROM tombstone t LEFT JOIN outbox_operation o ON o.id = t.operation_id
                        WHERE t.kind = 'day' AND (o.state IS NULL OR o.state != 'acknowledged')
                    ) OR EXISTS (
                        SELECT 1 FROM undone_key k LEFT JOIN outbox_operation o ON o.id = k.operation_id
                        WHERE o.state IS NULL OR o.state != 'acknowledged'
                    ) AS unconfirmed
                """)
            guard let row else { return RouteTileDeletionState(fingerprint: "", hasUnconfirmed: true) }
            let parts: [Int64] = [row["tombstones"], row["last_tombstone"], row["undone"], row["last_undo"], row["acked"]]
            return RouteTileDeletionState(
                fingerprint: parts.map(String.init).joined(separator: ":"), hasUnconfirmed: row["unconfirmed"])
        }
    }
}
