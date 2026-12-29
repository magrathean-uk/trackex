import Foundation
import GRDB
import TrackexCore

extension Schema {
    static func registerHubStoreMarkMigration(_ m: inout DatabaseMigrator) {
        m.registerMigration("0028-hub-store-mark") { db in
            // The last mark of the hub's database this phone saw (`HubStoreMark`) and the phone time it saw it.
            try db.execute(sql: """
                CREATE TABLE hub_store_mark (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    instance TEXT NOT NULL,
                    deletions INTEGER NOT NULL,
                    seen_ms INTEGER NOT NULL
                );
                """)
            // A delete sent again after a restore carries the tombstone's `deleted_at` as the hub's `before_ms`, so
            // points recorded since the first deletion stay on the hub. Nil for every other delete.
            try db.execute(sql: "ALTER TABLE outbox_operation ADD COLUMN resend_before_ms INTEGER")
        }
    }
}

// DEC-064: a restored hub database is noticed by its mark, and every confirmed deletion is sent again.
extension PhoneStore {
    /// Compares the mark a hub reply carried with the last one seen. A mark that is the same database with an equal
    /// or higher count is simply kept. A different instance, or a lower count, means the hub's database is not the
    /// one that confirmed our deletions (an older copy was restored): every tombstone whose delete the hub
    /// confirmed points at a new queued delete in the outbox, one for each target, so it applies again (its
    /// `confirmedAt` is nil) until the hub confirms the new one under the new mark. A confirmed import undo is queued
    /// again itself. Returns true when it did either.
    ///
    /// `requestedAt` is when the request that returned `mark` began. A mark going backwards is believed only when
    /// that is after the stored mark arrived, so two requests that overlapped cannot read as a restore.
    @discardableResult
    public func observeHubStore(_ mark: HubStoreMark, requestedAt: Date) async throws -> Bool {
        let nowMs = clock().storeMilliseconds
        let requestedMs = requestedAt.storeMilliseconds
        return try await writer.write { db in
            let stored = try Row.fetchOne(db, sql: "SELECT instance, deletions, seen_ms FROM hub_store_mark WHERE id = 1")
            func save() throws {
                try db.execute(sql: """
                    INSERT INTO hub_store_mark (id, instance, deletions, seen_ms) VALUES (1, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET instance = excluded.instance, deletions = excluded.deletions,
                                                  seen_ms = excluded.seen_ms
                    """, arguments: [mark.instance, mark.deletions, nowMs])
            }
            guard let stored else {
                try save()
                return false
            }
            let instance: String = stored["instance"]
            let deletions: Int64 = stored["deletions"]
            if instance == mark.instance, mark.deletions >= deletions {
                if mark.deletions > deletions { try save() }
                return false
            }
            let seenMs: Int64 = stored["seen_ms"]
            guard requestedMs > seenMs else { return false }
            try save()
            return try Self.requeueConfirmedDeletes(nowMs: nowMs, db)
        }
    }

    /// The cutoff a delete carries (`before_ms`): when the owner asked for it (`hubCutoff`), or for one sent again after a
    /// restore the time of the first deletion, or none for a day still to begin (`no_cutoff`). A request without one
    /// that is still to be sent once the day has begun takes one (`begunDayCutoff`). Only while
    /// a store mark is held: that mark is proof the hub sends the header and so takes the member
    /// (an older hub would refuse it). Nil for an import undo and for a delete an earlier build queued.
    public func resendCutoff(of operation: Int64) async throws -> Date? {
        let nowMs = clock().storeMilliseconds
        return try await writer.read { db in
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM hub_store_mark)") == true,
                  let row = try Row.fetchOne(db, sql: """
                      SELECT resend_before_ms, no_cutoff, delete_day,
                             (SELECT MAX(deleted_ms) FROM tombstone WHERE operation_id = o.id) AS deleted_ms
                      FROM outbox_operation o WHERE id = ?
                      """, arguments: [operation])
            else { return nil }
            var ms: Int64? = row["resend_before_ms"]
            if ms == nil, row["no_cutoff"] as Bool, let day: String = row["delete_day"], let deleted: Int64 = row["deleted_ms"] {
                ms = try Self.begunDayCutoff(day, deletedMs: deleted, nowMs: nowMs, db)
            }
            return ms.map(Date.init(storeMilliseconds:))
        }
    }

    /// The cutoff of a day that was deleted before it began, once it has: the deletion time, or past the last fix
    /// removed here that was dated after it, so what has been recorded on the day since stays. Nil until it begins.
    private static func begunDayCutoff(_ day: String, deletedMs: Int64, nowMs: Int64, _ db: Database) throws -> Int64? {
        let latestDay = PurgedArea.latestDay(of: Date(storeMilliseconds: nowMs))
        guard let local = LocalDay(day), local <= latestDay else { return nil }
        let removed = try Int64.fetchOne(db, sql: "SELECT MAX(t_ms) FROM deleted_fix WHERE day = ? AND area = 0",
                                         arguments: [day])
        return max(deletedMs, removed.map { $0 + 1 } ?? deletedMs)
    }

    /// The stored mark, for tests and diagnostics.
    public func hubStoreMark() async throws -> HubStoreMark? {
        try await writer.read { db in
            try Row.fetchOne(db, sql: "SELECT instance, deletions FROM hub_store_mark WHERE id = 1").map {
                HubStoreMark(instance: $0["instance"], deletions: $0["deletions"])
            }
        }
    }

    private static func requeueConfirmedDeletes(nowMs: Int64, _ db: Database) throws -> Bool {
        // One request for each target, also when it was deleted more than once: the latest cutoff covers the others.
        let confirmed = try Row.fetchAll(db, sql: """
            SELECT MAX(MAX(tombstone.deleted_ms, COALESCE(o.resend_before_ms, 0))) AS cutoff_ms,
                   MAX(o.no_cutoff) AS no_cutoff, o.delete_day, o.delete_lat, o.delete_lon, o.delete_radius_m
            FROM tombstone JOIN outbox_operation o ON o.id = tombstone.operation_id
            WHERE o.kind = 'delete' AND o.state = 'acknowledged'
            GROUP BY o.delete_day, o.delete_lat, o.delete_lon, o.delete_radius_m
            ORDER BY MIN(tombstone.id)
            """)
        for row in confirmed {
            // Sent again with the first deletion's cutoff, so it removes only what the hub held when
            // the phone deleted: points recorded and uploaded since stay (the phone's own copy covers the same).
            // A day deleted before it began stays without one until it begins; from then on the cutoff keeps what was
            // recorded on it. A delete an earlier build queued has no mark and takes the deletion time.
            let noCutoff: Bool = row["no_cutoff"]
            let dayText: String? = row["delete_day"]
            var cutoffMs: Int64? = row["cutoff_ms"]
            if noCutoff, let dayText {
                cutoffMs = try begunDayCutoff(dayText, deletedMs: row["cutoff_ms"], nowMs: nowMs, db)
            }
            try db.execute(sql: """
                INSERT INTO outbox_operation (kind, state, created_ms, delete_day, delete_lat, delete_lon,
                                              delete_radius_m, local_deleted, resend_before_ms, no_cutoff)
                VALUES ('delete', 'queued', ?, ?, ?, ?, ?, 0, ?, ?)
                """, arguments: [nowMs, row["delete_day"], row["delete_lat"], row["delete_lon"], row["delete_radius_m"],
                                 cutoffMs, noCutoff])
            try db.execute(sql: """
                UPDATE tombstone SET operation_id = ? WHERE operation_id IN (
                    SELECT id FROM outbox_operation WHERE kind = 'delete' AND state = 'acknowledged'
                        AND delete_day IS ? AND delete_lat IS ? AND delete_lon IS ? AND delete_radius_m IS ?)
                """, arguments: [db.lastInsertedRowID, row["delete_day"], row["delete_lat"], row["delete_lon"],
                                 row["delete_radius_m"]])
        }
        let undos = try requeueImportUndos(.acknowledged, db)
        guard !confirmed.isEmpty || undos > 0 else { return false }
        // Readers that cache what the tombstones hid refresh on this.
        try db.execute(sql: "UPDATE rules_revision SET value = value + 1")
        return true
    }
}
