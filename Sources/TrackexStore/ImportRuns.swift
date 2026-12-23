import Foundation
import GRDB
import TrackexCore

/// The independently verified position when the user requests an import undo.
public enum ImportUndoRecovery {
    @TaskLocal public static var position: HubRecoveryPosition?
}

/// One import as the Import screen lists it: a GPX file or a Health run that stored points (IMP-12).
public struct ImportRun: Sendable, Hashable, Identifiable {
    /// Where the undo's hub delete stands.
    public enum HubUndo: Sendable, Hashable {
        /// Waiting in the outbox (behind any batch in flight).
        case pending
        /// The hub removed the keys.
        case done
        /// The hub refused the delete; the points are gone from the phone only.
        case refused(String)
    }

    public var id: Int64
    public var source: PointSource
    public var title: String
    public var created: Date
    public var firstDay: LocalDay
    public var lastDay: LocalDay
    /// Points the import stored.
    public var pointCount: Int
    /// When it was undone; nil while it stands.
    public var undone: Date?
    /// Nil while it stands.
    public var hubUndo: HubUndo?
    /// Keys the hub left in place on undo because an earlier import (on this or an earlier install) wrote
    /// them there first (DEC-060); 0 until the hub replied.
    public var hubKept: Int = 0

    public init(
        id: Int64, source: PointSource, title: String, created: Date, firstDay: LocalDay, lastDay: LocalDay,
        pointCount: Int, undone: Date? = nil, hubUndo: HubUndo? = nil, hubKept: Int = 0
    ) {
        self.id = id
        self.source = source
        self.title = title
        self.created = created
        self.firstDay = firstDay
        self.lastDay = lastDay
        self.pointCount = pointCount
        self.undone = undone
        self.hubUndo = hubUndo
        self.hubKept = hubKept
    }
}

/// What one undo operation asks the hub to delete (`POST /v1/points/delete-keys`): one import source, the
/// token of the run that stored the keys, and their timestamps.
public struct UndoKeys: Sendable, Hashable {
    public var source: PointSource
    public var run: String
    public var timestamps: [Date]
}

/// The import an undo-capable sink stores its points under: a fresh token per GPX file or Health run,
/// so the run's row is created by its first commit that stores a point, inside that transaction.
public struct ImportRunTag: Sendable, Hashable {
    let token: String
    let source: PointSource
    let title: String
}

/// Import runs and their undo (DEC-058): the points of one run are removed at once and the hub is told
/// through a third kind of delete in the outbox FIFO, which names their keys (source and timestamps) and
/// nothing else. The removed keys stay as permanent tombstones, so a re-import of the same points is
/// dropped as deleted, as it is on the hub.
extension PhoneStore {
    /// Most keys one hub request names (the ingest batch limit).
    static let undoKeysPerOperation = Contract.maxOverlandFeatures

    /// The newest import runs that stored points, newest first, with their undo state.
    public func importRuns(limit: Int = 20) async throws -> [ImportRun] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT r.id, r.source, r.title, r.created_ms, r.first_day, r.last_day, r.point_count, r.undone_ms,
                       (SELECT COUNT(*) FROM outbox_operation o
                        WHERE o.delete_import = r.id AND o.state IN ('queued', 'in_flight')) AS waiting,
                       (SELECT o.error_code FROM outbox_operation o
                        WHERE o.delete_import = r.id AND o.state = 'quarantined' ORDER BY o.id LIMIT 1) AS refused,
                       (SELECT COALESCE(SUM(o.hub_kept), 0) FROM outbox_operation o
                        WHERE o.delete_import = r.id AND o.state = 'acknowledged') AS kept
                FROM import_run r WHERE r.point_count > 0 ORDER BY r.id DESC LIMIT ?
                """, arguments: [limit]).compactMap { row in
                guard let source = PointSource(rawValue: row["source"]),
                      let first = LocalDay(row["first_day"]), let last = LocalDay(row["last_day"])
                else { return nil }
                let undoneMs: Int64? = row["undone_ms"]
                var hub: ImportRun.HubUndo?
                if undoneMs != nil {
                    let waiting: Int = row["waiting"]
                    if let code: String = row["refused"] {
                        hub = .refused(code)
                    } else {
                        hub = waiting > 0 ? .pending : .done
                    }
                }
                return ImportRun(
                    id: row["id"], source: source, title: row["title"], created: Date(storeMilliseconds: row["created_ms"]),
                    firstDay: first, lastDay: last, pointCount: row["point_count"],
                    undone: undoneMs.map(Date.init(storeMilliseconds:)), hubUndo: hub, hubKept: row["kept"])
            }
        }
    }

    /// Undoes one import in one transaction: removes the points it stored (with their markers and
    /// pending-upload rows; tracking points and other imports' points carry another or no import id),
    /// drops batches not yet sent that are left empty, records every key the run ever stored as a permanent
    /// tombstone (also keys a day or area deletion removed since, DEC-060) and appends the hub deletes for
    /// them to the FIFO, behind every earlier operation, so a batch in flight finishes first. Each delete
    /// carries the run's token, so the hub removes only rows this run wrote. Returns the number of points
    /// removed; 0 for a run already undone.
    @discardableResult
    public func undoImport(_ id: Int64) async throws -> Int {
        let nowMs = clock().storeMilliseconds
        let recovery = ImportUndoRecovery.position
        return try await writer.write { db in try Self.undoImport(id, nowMs: nowMs, recovery: recovery, db) }
    }

    private static func undoImport(_ id: Int64, nowMs: Int64, recovery: HubRecoveryPosition?, _ db: Database) throws -> Int {
        guard let run = try Row.fetchOne(db, sql: "SELECT source, undone_ms FROM import_run WHERE id = ?", arguments: [id])
        else { throw StoreError.operationNotAvailable(id) }
        let undoneMs: Int64? = run["undone_ms"]
        guard undoneMs == nil else { return 0 }
        let source: String = run["source"]
        let keys = try Int64.fetchAll(
            db, sql: "SELECT t_ms FROM import_run_key WHERE import_id = ? ORDER BY t_ms", arguments: [id])
        var start = 0
        while start < keys.count {
            let chunk = keys[start..<min(start + undoKeysPerOperation, keys.count)]
            try db.execute(
                sql: """
                    INSERT INTO outbox_operation (kind, state, created_ms, delete_import, local_deleted)
                    VALUES ('delete', 'queued', ?, ?, ?)
                    """,
                arguments: [nowMs, id, chunk.count])
            let operation = db.lastInsertedRowID
            if let recovery {
                let binding = HubRecoveryMutation(position: recovery, operationID: UUID().uuidString)
                try saveRecoveryDelete(operation, recovery: binding, hold: false, db)
            }
            for t in chunk {
                try db.execute(
                    sql: """
                        INSERT INTO undone_key (t_ms, source, import_id, operation_id) VALUES (?, ?, ?, ?)
                        ON CONFLICT (t_ms, source) DO UPDATE SET
                            import_id = excluded.import_id, operation_id = excluded.operation_id
                        """,
                    arguments: [t, source, id, operation])
            }
            start += chunk.count
        }
        try db.execute(sql: "DELETE FROM point WHERE import_id = ?", arguments: [id])
        let removed = db.changesCount
        try retireEmptiedLandings(db)
        try db.execute(sql: """
            DELETE FROM outbox_operation
            WHERE kind = 'batch' AND state IN ('queued', 'quarantined')
              AND NOT EXISTS (SELECT 1 FROM pending_upload WHERE pending_upload.batch_id = outbox_operation.id)
            """)
        try db.execute(sql: "UPDATE import_run SET undone_ms = ? WHERE id = ?", arguments: [nowMs, id])
        return removed
    }

    /// Queues every import undo in `state` again, behind everything already in the outbox. The rows are kept, not
    /// copied, because `undoKeys` finds an operation's keys from the operations before it. An authorisation for an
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
                SELECT r.id, r.source, r.token, o.local_deleted,
                       (SELECT COALESCE(SUM(p.local_deleted), 0) FROM outbox_operation p
                        WHERE p.delete_import = o.delete_import AND p.id < o.id) AS skip
                FROM outbox_operation o JOIN import_run r ON r.id = o.delete_import
                WHERE o.id = ?
                """, arguments: [operation]),
                let source = PointSource(rawValue: op["source"]) else { return nil }
            let count: Int64 = op["local_deleted"] ?? 0
            let skip: Int64 = op["skip"]
            let keys = try Int64.fetchAll(
                db, sql: "SELECT t_ms FROM import_run_key WHERE import_id = ? ORDER BY t_ms LIMIT ? OFFSET ?",
                arguments: [op["id"] as Int64, count, skip])
            guard !keys.isEmpty else { return nil }
            return UndoKeys(source: source, run: op["token"], timestamps: keys.map(Date.init(storeMilliseconds:)))
        }
    }

    /// Stamps freshly stored points with their import run, creating the run with the commit that stores
    /// its first point. Throws for a run already undone, so nothing is stored under it afterwards.
    static func record(_ tag: ImportRunTag, points: [(id: Int64, day: LocalDay)], nowMs: Int64, _ db: Database) throws {
        guard let first = points.map(\.day).min(), let last = points.map(\.day).max() else { return }
        if let undone = try Row.fetchOne(
            db, sql: "SELECT undone_ms FROM import_run WHERE token = ?", arguments: [tag.token]),
           (undone["undone_ms"] as Int64?) != nil {
            throw StoreError.importUndone
        }
        try db.execute(
            sql: """
                INSERT INTO import_run (token, source, title, created_ms, first_day, last_day, point_count)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (token) DO UPDATE SET
                    first_day = min(first_day, excluded.first_day), last_day = max(last_day, excluded.last_day),
                    point_count = point_count + excluded.point_count
                """,
            arguments: [
                tag.token, tag.source.rawValue, tag.title, nowMs, first.description, last.description, points.count
            ])
        guard let run = try Int64.fetchOne(db, sql: "SELECT id FROM import_run WHERE token = ?", arguments: [tag.token])
        else { return }
        for p in points {
            try db.execute(sql: "UPDATE point SET import_id = ? WHERE id = ?", arguments: [run, p.id])
            try db.execute(
                sql: "INSERT OR IGNORE INTO import_run_key (import_id, t_ms) SELECT ?, t_ms FROM point WHERE id = ?",
                arguments: [run, p.id])
        }
    }
}
