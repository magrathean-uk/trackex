import Foundation
import GRDB
import TrackexCore

/// The undo of one import run (DEC-058). A run can hold more than a million points, so the undo is decided in one
/// short transaction and the stored points are removed after it, block by block, with room for other writes between.
extension PhoneStore {
    /// Hub deletes whose keys one block removes: 2,000 points at most.
    private static let undoOperationsPerBlock = 2

    /// Undoes one import. The first transaction decides it: the run counts as undone, its pending uploads go (so none
    /// of its points is shown or sent any more), batches not yet sent that are left empty are dropped, and the hub
    /// deletes for every key the run ever stored (also keys a day or area deletion removed since, DEC-060) join the
    /// FIFO behind every earlier operation, so a batch in flight finishes first. Each delete carries the run's token,
    /// so the hub removes only rows this run wrote. Then the points are removed with their markers and their keys
    /// kept as permanent tombstones, a block at a time; tracking points and other imports' points carry another or no
    /// import id. An undo cut off after the first transaction stands, and `finishImportUndos` removes the rest.
    /// Returns the number of points this call removed; 0 for a run already undone.
    @discardableResult
    public func undoImport(_ id: Int64) async throws -> Int {
        let nowMs = clock().storeMilliseconds
        let recovery = ImportUndoRecovery.position
        try await writer.write { db in try Self.beginUndo(id, nowMs: nowMs, recovery: recovery, db) }
        var removed = 0
        // An error here is not the undo's: what is left stays hidden and goes at the next start.
        while let count = try? await writer.write({ db in try Self.removeUndoneBlock(id, db) }) { removed += count }
        return removed
    }

    /// Removes what undos cut off part way left stored; the app calls it once the store is open. Returns the number
    /// of points removed.
    @discardableResult
    public func finishImportUndos() async throws -> Int {
        let unfinished = try await writer.read { db in
            try Int64.fetchAll(db, sql: "SELECT id FROM import_run WHERE undo_next_ms IS NOT NULL ORDER BY id")
        }
        var removed = 0
        for id in unfinished {
            while let count = try await writer.write({ db in try Self.removeUndoneBlock(id, db) }) { removed += count }
        }
        return removed
    }

    private static func beginUndo(_ id: Int64, nowMs: Int64, recovery: HubRecoveryPosition?, _ db: Database) throws {
        guard let run = try Row.fetchOne(db, sql: "SELECT source, undone_ms FROM import_run WHERE id = ?", arguments: [id])
        else { throw StoreError.operationNotAvailable(id) }
        let undoneMs: Int64? = run["undone_ms"]
        guard undoneMs == nil else { return }
        let requests = try undoRequests(id, db)
        for request in requests {
            try db.execute(
                sql: """
                    INSERT INTO outbox_operation (kind, state, created_ms, delete_import, local_deleted, delete_first_ms)
                    VALUES ('delete', 'queued', ?, ?, ?, ?)
                    """,
                arguments: [nowMs, id, request.count, request.first])
            if let recovery {
                let binding = HubRecoveryMutation(position: recovery, operationID: UUID().uuidString)
                try saveRecoveryDelete(db.lastInsertedRowID, recovery: binding, hold: false, db)
            }
        }
        try db.execute(
            sql: "DELETE FROM pending_upload WHERE point_id IN (SELECT id FROM point WHERE import_id = ?)", arguments: [id])
        try retireEmptiedLandings(db)
        try db.execute(sql: """
            DELETE FROM outbox_operation
            WHERE kind = 'batch' AND state IN ('queued', 'quarantined')
              AND NOT EXISTS (SELECT 1 FROM pending_upload WHERE pending_upload.batch_id = outbox_operation.id)
            """)
        try dropHeldPoints(ofSource: run["source"], db)
        try db.execute(
            sql: "UPDATE import_run SET undone_ms = ?, undo_next_ms = ? WHERE id = ?",
            arguments: [nowMs, requests.first?.first, id])
    }

    /// The first key and the number of keys of each hub delete a run needs, in time order.
    private static func undoRequests(_ id: Int64, _ db: Database) throws -> [(first: Int64, count: Int)] {
        var requests: [(first: Int64, count: Int)] = []
        let keys = try Int64.fetchCursor(
            db, sql: "SELECT t_ms FROM import_run_key WHERE import_id = ? ORDER BY t_ms", arguments: [id])
        while let key = try keys.next() {
            if let last = requests.last, last.count < undoKeysPerOperation {
                requests[requests.count - 1].count += 1
            } else {
                requests.append((key, 1))
            }
        }
        return requests
    }

    /// An import cut off inside a track leaves its last point held in the track's filter state, stored nowhere else.
    /// It goes with the undo; the break it stood before stays owed. An undo waits while an import runs, so no import
    /// loses a point here.
    private static func dropHeldPoints(ofSource source: String, _ db: Database) throws {
        let streams = try String.fetchAll(
            db, sql: "SELECT stream FROM filter_state WHERE stream LIKE ?", arguments: ["\(source):%"])
        for stream in streams {
            try FilterStateRows.save(ZoneFilterState(previousRaw: nil, previousRawInside: true), stream: stream, db)
        }
    }

    /// Removes the points of an undone run's next hub deletes and keeps their keys as tombstones, in one
    /// transaction; nil when nothing is left to remove.
    private static func removeUndoneBlock(_ id: Int64, _ db: Database) throws -> Int? {
        guard let run = try Row.fetchOne(
            db, sql: "SELECT source, undo_next_ms FROM import_run WHERE id = ? AND undo_next_ms IS NOT NULL", arguments: [id])
        else { return nil }
        let source: String = run["source"]
        let next: Int64 = run["undo_next_ms"]
        let requests = try Row.fetchAll(db, sql: """
            SELECT id, delete_first_ms FROM outbox_operation
            WHERE delete_import = ? AND delete_first_ms >= ? ORDER BY delete_first_ms LIMIT ?
            """, arguments: [id, next, undoOperationsPerBlock + 1])
        var removed = 0
        for (index, request) in requests.prefix(undoOperationsPerBlock).enumerated() {
            let first: Int64 = request["delete_first_ms"]
            let end: Int64 = index + 1 < requests.count ? requests[index + 1]["delete_first_ms"] : .max
            // A key two runs stored follows the later undo, whichever of the two is removed first.
            try db.execute(sql: """
                INSERT INTO undone_key (t_ms, source, import_id, operation_id)
                SELECT t_ms, ?, import_id, ? FROM import_run_key WHERE import_id = ? AND t_ms >= ? AND t_ms < ?
                ON CONFLICT (t_ms, source) DO UPDATE SET import_id = excluded.import_id, operation_id = excluded.operation_id
                    WHERE excluded.operation_id > undone_key.operation_id
                """, arguments: [source, request["id"] as Int64, id, first, end])
            // The plus sign keeps SQLite off the import index, which would read the whole run for every block.
            try db.execute(sql: """
                DELETE FROM point WHERE source = ? AND +import_id = ?
                  AND t_ms IN (SELECT t_ms FROM import_run_key WHERE import_id = ? AND t_ms >= ? AND t_ms < ?)
                """, arguments: [source, id, id, first, end])
            removed += db.changesCount
        }
        let rest: Int64? = requests.count > undoOperationsPerBlock ? requests[undoOperationsPerBlock]["delete_first_ms"] : nil
        try db.execute(sql: "UPDATE import_run SET undo_next_ms = ? WHERE id = ?", arguments: [rest, id])
        return removed
    }

    /// Queues every import undo in `state` again, behind everything already in the outbox. The rows are kept, not
    /// copied, because `undoKeys` finds an operation's keys through its row. An authorisation for an
    /// earlier state of the hub's history goes; `bindImportUndo` gives a new one when the hub needs it. Returns how
    /// many it queued.
    static func requeueImportUndos(_ state: OutboxOperationState, _ db: Database) throws -> Int {
        let undos = try Int64.fetchAll(
            db, sql: "SELECT id FROM outbox_operation WHERE delete_import IS NOT NULL AND state = ?",
            arguments: [state.rawValue])
        guard !undos.isEmpty else { return 0 }
        let place = (try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM outbox_operation") ?? 0) + 1
        for id in undos {
            try db.execute(sql: "DELETE FROM recovery_delete WHERE operation_id = ?", arguments: [id])
            try db.execute(sql: """
                UPDATE outbox_operation SET state = 'queued', error_code = NULL, hub_deleted = NULL, hub_kept = NULL,
                    acked_ms = NULL, order_key = ?
                WHERE id = ?
                """, arguments: [place, id])
        }
        return undos.count
    }

    /// The keys an undo's hub delete names, with the token of the run that stored them; nil when the
    /// operation names none. They come from the run's own key history, which never changes once it is undone:
    /// the run's delete operations were queued together, each for the next `local_deleted` keys in time order.
    /// So a key two runs stored is named by both undos, whichever undo the local tombstone (`undone_key`) is
    /// linked to.
    public func undoKeys(operation: Int64) async throws -> UndoKeys? {
        try await writer.read { db in
            guard let op = try Row.fetchOne(db, sql: """
                SELECT r.id, r.source, r.token, o.local_deleted, o.delete_first_ms
                FROM outbox_operation o JOIN import_run r ON r.id = o.delete_import
                WHERE o.id = ?
                """, arguments: [operation]),
                let source = PointSource(rawValue: op["source"]) else { return nil }
            let run: Int64 = op["id"]
            let count: Int64 = op["local_deleted"] ?? 0
            let keys: [Int64]
            if let first: Int64 = op["delete_first_ms"] {
                keys = try Int64.fetchAll(
                    db, sql: "SELECT t_ms FROM import_run_key WHERE import_id = ? AND t_ms >= ? ORDER BY t_ms LIMIT ?",
                    arguments: [run, first, count])
            } else {
                // Queued before the first key was kept: count the keys of the operations before it.
                let skip = try Int64.fetchOne(db, sql: """
                    SELECT COALESCE(SUM(local_deleted), 0) FROM outbox_operation WHERE delete_import = ? AND id < ?
                    """, arguments: [run, operation]) ?? 0
                keys = try Int64.fetchAll(
                    db, sql: "SELECT t_ms FROM import_run_key WHERE import_id = ? ORDER BY t_ms LIMIT ? OFFSET ?",
                    arguments: [run, count, skip])
            }
            guard !keys.isEmpty else { return nil }
            return UndoKeys(source: source, run: op["token"], timestamps: keys.map(Date.init(storeMilliseconds:)))
        }
    }
}
