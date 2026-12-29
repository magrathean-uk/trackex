import GRDB

/// Which waiting rows form a managed upload. Positions and history outlive their uploads, so every read here is bounded
/// by the queue or the window, and `CROSS JOIN` and `INDEXED BY` keep that so with or without `ANALYZE`.
extension ManagedInputRows {
    private static let waiting = """
        FROM pending_upload INDEXED BY pending_upload_batch
        WHERE pending_upload.batch_id IS NULL AND \(PhoneStore.notHeld)
        """

    static func candidateIDs(
        matching cohort: Cohort, limit: Int, liveScanWindow: Int, _ db: Database
    ) throws -> [Int64] {
        var live = cohort.position == nil
            ? try Self.liveUnpositioned(limit: limit, liveScanWindow: liveScanWindow, db)
            : try Self.oldestPositioned(matching: cohort, limit: limit, liveOnlyWithin: liveScanWindow, db)
        if live.count < limit {
            let chosen = Set(live)
            let rest = cohort.position == nil
                ? try Self.oldestUnpositioned(limit: limit, scanWindow: max(limit, liveScanWindow), db)
                : try Self.oldestPositioned(matching: cohort, limit: limit, liveOnlyWithin: nil, db)
            live += rest.filter { !chosen.contains($0) }.prefix(limit - live.count)
        }
        return live
    }

    /// The live rows with no recorded position among the newest `liveScanWindow` unbatched rows.
    private static func liveUnpositioned(limit: Int, liveScanWindow: Int, _ db: Database) throws -> [Int64] {
        try Int64.fetchAll(db, sql: """
            SELECT window.point_id
            FROM (SELECT pending_upload.point_id \(waiting) ORDER BY pending_upload.point_id DESC LIMIT ?) AS window
            CROSS JOIN point ON point.id = window.point_id
            LEFT JOIN point_input_position AS admission ON admission.point_id = window.point_id
            WHERE point.source IN ('phone', 'watch') AND admission.point_id IS NULL
            ORDER BY window.point_id LIMIT ?
            """, arguments: [liveScanWindow, limit])
    }

    /// The oldest unbatched rows of a positioned cohort, in point order. With `liveOnlyWithin`, only phone and watch
    /// rows among that many newest unbatched rows.
    ///
    /// The queue and the cohort's index are both read in point order, and whichever is behind seeks to the other. A
    /// dense cohort is read in step and stops at `limit`; uploaded history, which is only in the index, and waiting rows
    /// of another cohort, which are only in the queue, are each passed over in one seek where they lie together.
    private static func oldestPositioned(
        matching cohort: Cohort, limit: Int, liveOnlyWithin window: Int?, _ db: Database
    ) throws -> [Int64] {
        guard let identity = cohort.identity, let generation = cohort.generation, let revision = cohort.revision else {
            return []
        }
        // The oldest row of the window; nil when fewer rows wait than it holds.
        let floor = try window.flatMap { window in
            try Int64.fetchOne(db, sql: """
                SELECT pending_upload.point_id \(waiting) ORDER BY pending_upload.point_id DESC LIMIT 1 OFFSET ?
                """, arguments: [max(0, window - 1)])
        }
        let liveJoin = window == nil ? "" : "CROSS JOIN point ON point.id = pending_upload.point_id"
        let liveFilter = window == nil ? "" : "AND point.source IN ('phone', 'watch')"
        var queue = AscendingIDs(statement: try db.makeStatement(sql: """
            SELECT pending_upload.point_id FROM pending_upload INDEXED BY pending_upload_batch
            \(liveJoin)
            WHERE pending_upload.batch_id IS NULL AND \(PhoneStore.notHeld) \(liveFilter)
              AND pending_upload.point_id >= ?
            ORDER BY pending_upload.point_id
            """), arguments: [])
        var positioned = AscendingIDs(statement: try db.makeStatement(sql: """
            SELECT point_id FROM point_input_position INDEXED BY point_input_cohort
            WHERE recovery_identity = ? AND generation = ? AND revision = ? AND point_id >= ?
            ORDER BY point_id
            """), arguments: [identity, generation, revision])

        var found: [Int64] = []
        try queue.seek(to: floor ?? 0)
        if let first = queue.current { try positioned.seek(to: first) }
        while found.count < limit, let waitingID = queue.current, let positionedID = positioned.current {
            if waitingID < positionedID {
                try queue.seek(to: positionedID)
            } else if positionedID < waitingID {
                try positioned.seek(to: waitingID)
            } else {
                found.append(waitingID)
                guard found.count < limit else { break }
                try queue.advance()
                try positioned.advance()
            }
        }
        return found
    }

    /// The oldest rows with no recorded position, looked for among the oldest `scanWindow` unbatched rows only. A missing
    /// position has no index entry to search for, so a few such rows in a large positioned backlog would otherwise cost
    /// a read of all of it. A row past the window goes out once the rows before it have. An anchor that is not live is
    /// the oldest row, so it always lies inside the window. The rows come in the order of the queue's index and reading
    /// stops at `limit`, so a backlog without positions costs one batch, not one window.
    static func oldestUnpositioned(limit: Int, scanWindow: Int, _ db: Database) throws -> [Int64] {
        let rows = try Int64?.fetchCursor(db, sql: """
            SELECT CASE WHEN EXISTS (SELECT 1 FROM point_input_position AS admission
                                     WHERE admission.point_id = pending_upload.point_id)
                   THEN NULL ELSE pending_upload.point_id END
            \(waiting)
            ORDER BY pending_upload.point_id LIMIT ?
            """, arguments: [scanWindow])
        var found: [Int64] = []
        while found.count < limit, let unpositioned = try rows.next() {
            if let id = unpositioned { found.append(id) }
        }
        return found
    }

    static func anchor(_ db: Database, liveScanWindow: Int) throws -> Int64? {
        if let live = try Int64.fetchOne(db, sql: """
            SELECT window.point_id
            FROM (SELECT pending_upload.point_id \(waiting) ORDER BY pending_upload.point_id DESC LIMIT ?) AS window
            CROSS JOIN point ON point.id = window.point_id
            WHERE point.source IN ('phone', 'watch')
            ORDER BY window.point_id LIMIT 1
            """, arguments: [liveScanWindow]) {
            return live
        }
        return try Int64.fetchOne(db, sql: """
            SELECT pending_upload.point_id \(waiting) ORDER BY pending_upload.point_id LIMIT 1
            """)
    }
}

/// Point ids in ascending order from a statement whose last argument is the first id wanted.
private struct AscendingIDs {
    let statement: Statement
    let arguments: StatementArguments
    private(set) var current: Int64?
    private var next: (() throws -> Int64?)?

    init(statement: Statement, arguments: StatementArguments) {
        self.statement = statement
        self.arguments = arguments
    }

    /// Moves to the first id at or after `id` through the index, past whatever lies between.
    mutating func seek(to id: Int64) throws {
        let cursor = try Int64.fetchCursor(statement, arguments: arguments + [id])
        next = { try cursor.next() }
        try advance()
    }

    mutating func advance() throws {
        current = try next?()
    }
}
