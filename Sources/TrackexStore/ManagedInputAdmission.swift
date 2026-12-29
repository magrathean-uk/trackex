import Foundation
import GRDB
import TrackexCore

/// The immutable request identity and digest reserved before a managed upload starts.
public struct ManagedInputAttempt: Sendable, Equatable {
    public let operationID: String
    public let position: HubRecoveryPosition
    public let bodyDigest: Data
    public let watchPrivacyGaps: [WatchPrivacyGap]
    public let received: Int

    public init(
        operationID: String, position: HubRecoveryPosition, bodyDigest: Data,
        watchPrivacyGaps: [WatchPrivacyGap], received: Int
    ) {
        self.operationID = operationID
        self.position = position
        self.bodyDigest = bodyDigest
        self.watchPrivacyGaps = watchPrivacyGaps
        self.received = received
    }
}

enum ManagedInputRows {
    private struct StoredGap: Codable {
        let deviceID: String
        let afterMilliseconds: Int64

        // swiftlint:disable:next nesting
        enum CodingKeys: String, CodingKey {
            case deviceID = "device_id"
            case afterMilliseconds = "after_ms"
        }
    }

    private struct Cohort: Hashable {
        let identity: String?
        let generation: Int64?
        let revision: Int64?

        var position: HubRecoveryPosition? {
            guard let identity, let generation, let revision else { return nil }
            return HubRecoveryPosition(identity: identity, generation: UInt64(generation), revision: UInt64(revision))
        }
    }

    static func record(_ pointID: Int64, position: HubRecoveryPosition?, _ db: Database) throws {
        guard let position else { return }
        try validate(position)
        // Cached: an import runs it once for every point.
        let insert = try db.cachedStatement(sql: """
            INSERT INTO point_input_position (point_id, recovery_identity, generation, revision)
            VALUES (?, ?, ?, ?)
            ON CONFLICT (point_id) DO NOTHING
            """)
        try insert.execute(
            arguments: [pointID, position.identity, Int64(position.generation), Int64(position.revision)])
    }

    static func position(for batch: Int64, _ db: Database) throws -> HubRecoveryPosition? {
        let cohorts = try Self.cohorts(for: batch, db)
        guard cohorts.count <= 1 else { throw StoreError.mixedInputAdmission(batch) }
        return cohorts.first?.position
    }

    static func formCohort(limit: Int, liveScanWindow: Int, _ db: Database) throws -> [Int64]? {
        guard let anchor = try Self.anchor(db, liveScanWindow: liveScanWindow) else { return nil }
        return try Self.candidateIDs(matching: Self.cohort(for: anchor, db), limit: limit,
                                     liveScanWindow: liveScanWindow, db)
    }

    private static func cohort(for pointID: Int64, _ db: Database) throws -> Cohort {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT recovery_identity, generation, revision FROM point_input_position WHERE point_id = ?
            """, arguments: [pointID]) else {
            return Cohort(identity: nil, generation: nil, revision: nil)
        }
        let cohort = Cohort(identity: row["recovery_identity"], generation: row["generation"], revision: row["revision"])
        guard cohort.position != nil else { throw StoreError.invalidInputAttempt }
        return cohort
    }

    private static func candidateIDs(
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
            FROM (
                SELECT pending_upload.point_id FROM pending_upload
                WHERE pending_upload.batch_id IS NULL AND \(PhoneStore.notHeld)
                ORDER BY pending_upload.point_id DESC LIMIT ?
            ) AS window
            JOIN point ON point.id = window.point_id
            LEFT JOIN point_input_position AS admission ON admission.point_id = window.point_id
            WHERE point.source IN ('phone', 'watch') AND admission.point_id IS NULL
            ORDER BY window.point_id LIMIT ?
            """, arguments: [liveScanWindow, limit])
    }

    /// The oldest unbatched rows of a positioned cohort, read in the order of the cohort's index so that reading stops
    /// at `limit`. With `liveOnlyWithin`, only phone and watch rows among that many newest unbatched rows. A position
    /// outlives its upload, so the walk is kept between the oldest and the newest row that can be taken.
    private static func oldestPositioned(
        matching cohort: Cohort, limit: Int, liveOnlyWithin window: Int?, _ db: Database
    ) throws -> [Int64] {
        guard let identity = cohort.identity, let generation = cohort.generation, let revision = cohort.revision else {
            return []
        }
        let waiting = "FROM pending_upload WHERE pending_upload.batch_id IS NULL AND \(PhoneStore.notHeld)"
        // The oldest row of the window; nil when fewer rows wait than it holds.
        let floor = try window.flatMap { window in
            try Int64.fetchOne(db, sql: """
                SELECT pending_upload.point_id \(waiting) ORDER BY pending_upload.point_id DESC LIMIT 1 OFFSET ?
                """, arguments: [max(0, window - 1)])
        }
        let liveJoin = window == nil ? "" : "CROSS JOIN point ON point.id = admission.point_id"
        let liveFilter = window == nil ? "" : "AND point.source IN ('phone', 'watch')"
        return try Int64.fetchAll(db, sql: """
            SELECT admission.point_id FROM point_input_position AS admission
            CROSS JOIN pending_upload ON pending_upload.point_id = admission.point_id
            \(liveJoin)
            WHERE admission.recovery_identity = ? AND admission.generation = ? AND admission.revision = ?
              AND admission.point_id >= COALESCE(?, (SELECT MIN(pending_upload.point_id) \(waiting)))
              AND admission.point_id <= (SELECT MAX(pending_upload.point_id) \(waiting))
              AND pending_upload.batch_id IS NULL AND \(PhoneStore.notHeld) \(liveFilter)
            ORDER BY admission.point_id LIMIT ?
            """, arguments: [identity, generation, revision, floor, limit])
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
            FROM pending_upload
            WHERE pending_upload.batch_id IS NULL AND \(PhoneStore.notHeld)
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
            SELECT window.point_id FROM (
                SELECT pending_upload.point_id FROM pending_upload
                WHERE pending_upload.batch_id IS NULL AND \(PhoneStore.notHeld)
                ORDER BY pending_upload.point_id DESC LIMIT ?
            ) AS window
            JOIN point ON point.id = window.point_id
            WHERE point.source IN ('phone', 'watch')
            ORDER BY window.point_id LIMIT 1
            """, arguments: [liveScanWindow]) {
            return live
        }
        return try Int64.fetchOne(db, sql: """
            SELECT point_id FROM pending_upload
            WHERE batch_id IS NULL AND \(PhoneStore.notHeld)
            ORDER BY point_id LIMIT 1
            """)
    }

    static func attempt(for batch: Int64, _ db: Database) throws -> ManagedInputAttempt? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT operation_id, recovery_identity, generation, revision, body_digest, watch_privacy_gaps,
                   received_count
            FROM managed_input_attempt WHERE batch_id = ?
            """, arguments: [batch]) else { return nil }
        let generation: Int64 = row["generation"]
        let revision: Int64 = row["revision"]
        let position = HubRecoveryPosition(
            identity: row["recovery_identity"], generation: UInt64(generation), revision: UInt64(revision))
        let gaps = try JSONDecoder().decode([StoredGap].self, from: row["watch_privacy_gaps"] as Data)
        let attempt = ManagedInputAttempt(
            operationID: row["operation_id"], position: position, bodyDigest: row["body_digest"],
            watchPrivacyGaps: gaps.map { WatchPrivacyGap(deviceID: $0.deviceID, afterMilliseconds: $0.afterMilliseconds) },
            received: row["received_count"])
        try validate(attempt)
        return attempt
    }

    // The transaction verifies all parts of the reserved upload together.
    // swiftlint:disable:next function_parameter_count
    static func reserve(
        _ attempt: ManagedInputAttempt, batch: Int64, points: [Point], gaps: [WatchPrivacyGap],
        position: HubRecoveryPosition?, nowMs: Int64, _ db: Database
    ) throws {
        try validate(attempt)
        guard let position, attempt.position == position, attempt.received == points.count,
              attempt.watchPrivacyGaps == gaps,
              try String.fetchOne(db, sql: "SELECT state FROM outbox_operation WHERE id = ? AND kind = 'batch'",
                                  arguments: [batch]) == "in_flight" else {
            throw StoreError.invalidInputAttempt
        }
        if let existing = try Self.attempt(for: batch, db) {
            if existing == attempt { return }
            // Keep the old operation discoverable by later managed deletes. A request whose
            // receipt was absent can still land after the replacement is reserved.
            try db.execute(sql: """
                INSERT INTO outbox_operation (kind, state, created_ms)
                VALUES ('batch', 'acknowledged', ?)
                """, arguments: [nowMs])
            let archivedBatch = db.lastInsertedRowID
            try db.execute(sql: "UPDATE managed_input_attempt SET batch_id = ? WHERE batch_id = ?",
                           arguments: [archivedBatch, batch])
        }
        let storedGaps = try JSONEncoder().encode(attempt.watchPrivacyGaps.map {
            StoredGap(deviceID: $0.deviceID, afterMilliseconds: $0.afterMilliseconds)
        })
        try db.execute(sql: """
            INSERT INTO managed_input_attempt (
                batch_id, operation_id, recovery_identity, generation, revision, body_digest,
                watch_privacy_gaps, received_count, created_ms
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [
                batch, attempt.operationID, position.identity, Int64(position.generation), Int64(position.revision),
                attempt.bodyDigest, storedGaps, attempt.received, nowMs
            ])
    }

    static func validate(_ attempt: ManagedInputAttempt) throws {
        try validate(attempt.position)
        guard OverlandCodec.isImportRunToken(attempt.operationID), attempt.bodyDigest.count == 32,
              (1...Contract.maxOverlandFeatures).contains(attempt.received),
              attempt.watchPrivacyGaps.count <= Contract.maxOverlandFeatures,
              attempt.watchPrivacyGaps == attempt.watchPrivacyGaps.sorted(by: gapOrder) else {
            throw StoreError.invalidInputAttempt
        }
    }

    static func validate(_ position: HubRecoveryPosition) throws {
        guard OverlandCodec.isImportRunToken(position.identity), position.generation <= position.revision,
              position.revision <= UInt64(Int64.max) else {
            throw StoreError.invalidInputAttempt
        }
    }

    private static func cohorts(for batch: Int64, _ db: Database) throws -> Set<Cohort> {
        let rows = try Row.fetchAll(db, sql: """
            SELECT DISTINCT admission.recovery_identity, admission.generation, admission.revision
            FROM pending_upload
            LEFT JOIN point_input_position AS admission ON admission.point_id = pending_upload.point_id
            WHERE pending_upload.batch_id = ?
            """, arguments: [batch])
        return try Set(rows.map { row in
            let cohort = Cohort(identity: row["recovery_identity"], generation: row["generation"], revision: row["revision"])
            if cohort.identity == nil, cohort.generation == nil, cohort.revision == nil { return cohort }
            guard cohort.position != nil else { throw StoreError.invalidInputAttempt }
            return cohort
        })
    }

    private static func gapOrder(_ left: WatchPrivacyGap, _ right: WatchPrivacyGap) -> Bool {
        (left.deviceID, left.afterMilliseconds) < (right.deviceID, right.afterMilliseconds)
    }
}

extension PhoneStore {
    /// Bind eligible legacy rows only after the current generation has been verified.
    public func bindUnpositionedInput(_ batch: Int64, acceptance: HubInputAcceptance) async throws {
        guard let cutoff = acceptance.recordedAtOrAfter else { return }
        let position = acceptance.position
        try ManagedInputRows.validate(position)
        let cutoffMs = HeldBatchRows.firstMillisecond(notBefore: cutoff)
        try await writer.write { db in
            guard try ManagedInputRows.attempt(for: batch, db) == nil,
                  try ManagedInputRows.position(for: batch, db) == nil else { return }
            try db.execute(sql: """
                INSERT INTO point_input_position (point_id, recovery_identity, generation, revision)
                SELECT p.id, ?, ?, ? FROM point p
                JOIN pending_upload u ON u.point_id = p.id
                WHERE u.batch_id = ? AND p.t_ms >= ?
                  AND NOT EXISTS (SELECT 1 FROM point_input_position a WHERE a.point_id = p.id)
                """, arguments: [position.identity, Int64(position.generation), Int64(position.revision), batch, cutoffMs])
            if db.changesCount > 0 {
                // Older rows form their own held batch; they must not prevent eligible input from sending. A row an area
                // delete holds back stays put: unbatched it would never be formed into a batch again.
                try db.execute(sql: """
                    UPDATE pending_upload SET batch_id = NULL WHERE batch_id = ?
                    AND NOT EXISTS (SELECT 1 FROM point_input_position a WHERE a.point_id = pending_upload.point_id)
                    AND \(PhoneStore.notHeld)
                    """, arguments: [batch])
                try Self.separateHeldRows(of: batch, db)
            }
        }
    }
}

extension PhoneStore {
    /// Rows an area delete holds back and the cutoff left unbound would make the batch's input mixed, and the managed
    /// send would quarantine the eligible rows with them. They move to an operation of their own in the same place of
    /// the FIFO, so the hold and the delete's ordering stay as they were.
    fileprivate static func separateHeldRows(of batch: Int64, _ db: Database) throws {
        let held = try Int64.fetchAll(db, sql: """
            SELECT pending_upload.point_id FROM pending_upload
            WHERE pending_upload.batch_id = ?
              AND NOT EXISTS (SELECT 1 FROM point_input_position a WHERE a.point_id = pending_upload.point_id)
            ORDER BY pending_upload.point_id
            """, arguments: [batch])
        guard !held.isEmpty else { return }
        try db.execute(sql: """
            INSERT INTO outbox_operation (kind, state, created_ms, order_key, root_id)
            SELECT 'batch', 'queued', created_ms, COALESCE(order_key, id), NULL FROM outbox_operation WHERE id = ?
            """, arguments: [batch])
        let own = db.lastInsertedRowID
        for id in held {
            try db.execute(sql: "UPDATE pending_upload SET batch_id = ? WHERE point_id = ?", arguments: [own, id])
        }
    }
}

extension Schema {
    static func registerManagedInputMigration(_ m: inout DatabaseMigrator) {
        m.registerMigration("0026-managed-input") { db in
            try db.execute(sql: """
                CREATE TABLE point_input_position (
                    point_id INTEGER PRIMARY KEY REFERENCES point(id) ON DELETE CASCADE,
                    recovery_identity TEXT NOT NULL,
                    generation INTEGER NOT NULL CHECK (generation >= 0),
                    revision INTEGER NOT NULL CHECK (revision >= 0 AND revision >= generation)
                );
                CREATE INDEX point_input_cohort
                    ON point_input_position(recovery_identity, generation, revision, point_id);
                ALTER TABLE watch_held ADD COLUMN recovery_identity TEXT;
                ALTER TABLE watch_held ADD COLUMN recovery_generation INTEGER;
                ALTER TABLE watch_held ADD COLUMN recovery_revision INTEGER;
                ALTER TABLE watch_held ADD COLUMN recorded_after_ms INTEGER;
                CREATE TABLE managed_input_attempt (
                    batch_id INTEGER PRIMARY KEY REFERENCES outbox_operation(id) ON DELETE CASCADE,
                    operation_id TEXT NOT NULL UNIQUE,
                    recovery_identity TEXT NOT NULL,
                    generation INTEGER NOT NULL CHECK (generation >= 0),
                    revision INTEGER NOT NULL CHECK (revision >= 0 AND revision >= generation),
                    body_digest BLOB NOT NULL CHECK (length(body_digest) = 32),
                    watch_privacy_gaps BLOB NOT NULL,
                    received_count INTEGER NOT NULL CHECK (received_count > 0),
                    created_ms INTEGER NOT NULL
                );
                """)
        }
    }

}
