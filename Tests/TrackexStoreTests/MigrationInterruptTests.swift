import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// A migration cut off inside its transaction (the launch killed mid-upgrade) and the launch's pending-upgrade check.
@Suite struct MigrationInterruptTests {
    struct Interrupted: Error {}

    static let lastBuildMigration = "0021-outbox-landing-window"

    /// A store as a build that stopped at `lastBuildMigration` left it, with one synthetic point.
    static func olderStore(at path: String) throws {
        let queue = try DatabaseQueue(path: path)
        try Schema.migrator.migrate(queue, upTo: lastBuildMigration)
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO point (t_ms, utc_offset_min, day, lat, lon, horizontal_accuracy, speed, course,
                    source, synthetic, break_before, keep)
                VALUES (1, 0, '2026-01-01', 10, -30, 5, 1, 0, 'phone', 0, 0, 0)
                """)
        }
    }

    static func schema(at path: String) throws -> (sql: [String], applied: [String]) {
        let queue = try DatabaseQueue(path: path)
        return try queue.read { db in
            (try String.fetchAll(db, sql: "SELECT sql FROM sqlite_schema WHERE sql IS NOT NULL ORDER BY type, name"),
             try Schema.migrator.appliedMigrations(db))
        }
    }

    @Test func aMigrationInterruptedInsideItsTransactionLeavesTheOldSchemaAndCompletesOnTheNextOpen() throws {
        let temporary = try TempDatabase()
        try Self.olderStore(at: temporary.path)
        let before = try Self.schema(at: temporary.path)
        #expect(before.applied.count < Schema.migrationIdentifiers.count, "the older store has migrations pending")

        let reached = Mutex<[Int]>([])
        #expect(throws: Interrupted.self) {
            try PhoneStore(path: temporary.path, migrationCommit: { index in
                reached.withLock { $0.append(index) }
                throw Interrupted()
            })
        }
        #expect(reached.withLock { $0 } == [0], "the first pending migration was cut off just before its commit")
        let after = try Self.schema(at: temporary.path)
        #expect(after.sql == before.sql)
        #expect(after.applied == before.applied)

        let reopened = try temporary.open()
        #expect(try reopened.appliedMigrations() == Schema.migrationIdentifiers)
        #expect(try reopened.rowCount("point") == 1)
    }

    /// An empty store from build 10 is cut off before each migration commit in turn; whichever commit it reached,
    /// the reopened store is an upgrade, never a fresh install waiting for its zones.
    @Test func anEmptyUpgradedStoreCutOffAtAnyMigrationIsNeverFresh() throws {
        let done = try #require(Schema.migrationIdentifiers.firstIndex(of: "0010-watch-held")) + 1
        for cutoff in 0..<(Schema.migrationIdentifiers.count - done) {
            let temporary = try TempDatabase()
            do {
                let queue = try DatabaseQueue(path: temporary.path)
                try Schema.migrator.migrate(queue, upTo: "0010-watch-held")
            }
            #expect(throws: Interrupted.self, "cut off before commit \(cutoff)") {
                try PhoneStore(path: temporary.path, migrationCommit: { index in
                    if index == cutoff { throw Interrupted() }
                })
            }
            #expect(try Self.schema(at: temporary.path).applied == Array(Schema.migrationIdentifiers.prefix(done + cutoff)))
            let store = try temporary.open()
            #expect(try store.appliedMigrations() == Schema.migrationIdentifiers)
            #expect(try !store.isFreshInstall(), "cut off before commit \(cutoff)")
        }
    }

    /// The first launch is ended while the empty store is still being made: the next one still opens a fresh install,
    /// which waits for its zones (`InterruptedInstallTests` holds the rule for every migration).
    @Test(arguments: [0, 5]) func aStoreWhoseFirstLaunchWasCutOffOpensAsAFreshInstall(cutoff: Int) throws {
        let temporary = try TempDatabase()
        #expect(throws: Interrupted.self) {
            try PhoneStore(path: temporary.path, migrationCommit: { index in
                if index == cutoff { throw Interrupted() }
            })
        }
        #expect(try Self.schema(at: temporary.path).applied.contains(Schema.zoneRecordsMigration) == false)
        let store = try temporary.open()
        #expect(try store.appliedMigrations() == Schema.migrationIdentifiers)
        #expect(try store.isFreshInstall())
    }

    @Test func interruptedPointIdentityUpgradePreservesReferencesAndRetriesOnReopen() throws {
        let temporary = try TempDatabase()
        try Self.olderStore(at: temporary.path)
        do {
            let queue = try DatabaseQueue(path: temporary.path)
            try queue.write { db in
                try db.execute(sql: """
                    UPDATE point SET event = 'arrived' WHERE id = 1;
                    INSERT INTO import_run (id, token, source, title, created_ms, first_day, last_day, point_count)
                    VALUES (12, 'fixture', 'health', 'Fixture', 4, '2026-01-01', '2026-01-01', 1);
                    INSERT INTO point (id, t_ms, utc_offset_min, day, lat, lon, horizontal_accuracy, speed, course,
                        source, synthetic, break_before, keep, import_id, watch_install, upload_withdrawn)
                    VALUES (8, 2, 0, '2026-01-01', 11, -31, 5, 1, 0, 'health', 0, 0, 0, 12, NULL, 1);
                    INSERT INTO marker (point_id, event) VALUES (1, 'arrived');
                    INSERT INTO outbox_operation (id, kind, created_ms, state) VALUES (3, 'batch', 4, 'queued');
                    INSERT INTO pending_upload (point_id, batch_id) VALUES (1, 3);
                    INSERT INTO watch_ack (install_id, acked_seq, committed_seq) VALUES ('fixture-watch', 8, 6);
                    """)
            }
        }
        let before = try Self.schema(at: temporary.path)
        let reached = Mutex<[Int]>([])
        #expect(throws: Interrupted.self) {
            try PhoneStore(path: temporary.path, migrationCommit: { index in
                reached.withLock { $0.append(index) }
                throw Interrupted()
            })
        }
        #expect(reached.withLock { $0 } == [0])
        let after = try Self.schema(at: temporary.path)
        #expect(after.sql == before.sql)
        #expect(after.applied == before.applied)

        for _ in 0..<2 {
            let store = try temporary.open()
            #expect(try store.appliedMigrations() == Schema.migrationIdentifiers)
            try verifyReferences(store)
        }
    }

    private func landingRows(at path: String) throws -> [String] {
        let queue = try DatabaseQueue(path: path)
        return try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM outbox_operation ORDER BY id").map(\.description)
        }
    }

    @Test func anInterruptedLandingIndexUpgradeKeepsTheHistoryAndCompletesOnTheNextOpen() throws {
        let temporary = try TempDatabase()
        do {
            let queue = try DatabaseQueue(path: temporary.path)
            try Schema.migrator.migrate(queue, upTo: Schema.deletionEvidenceMigration)
            try queue.write { db in
                // An ended window, a pending cancellation, the legacy sentinel, no window and a waiting delete.
                try db.execute(sql: """
                    INSERT INTO outbox_operation (kind, state, created_ms, landing_until_ms) VALUES
                        ('batch', 'acknowledged', 1, 1000), ('batch', 'acknowledged', 2, -2),
                        ('batch', 'in_flight', 3, -1), ('batch', 'queued', 4, NULL), ('delete', 'queued', 5, NULL)
                    """)
            }
        }
        let before = try Self.schema(at: temporary.path)
        let rows = try landingRows(at: temporary.path)
        #expect(rows.count == 5)

        let reached = Mutex<[Int]>([])
        #expect(throws: Interrupted.self) {
            try PhoneStore(path: temporary.path, migrationCommit: { index in
                reached.withLock { $0.append(index) }
                throw Interrupted()
            })
        }
        #expect(reached.withLock { $0 } == [0])
        let after = try Self.schema(at: temporary.path)
        #expect(after.sql == before.sql, "the index is rolled back")
        #expect(after.applied == before.applied)
        #expect(try landingRows(at: temporary.path) == rows)

        for _ in 0..<2 {
            let store = try temporary.open()
            #expect(try store.appliedMigrations() == Schema.migrationIdentifiers)
            try store.close()
            #expect(try Self.schema(at: temporary.path).sql.contains { $0.contains(Schema.landingIndex) })
            #expect(try landingRows(at: temporary.path) == rows)
        }
    }

    private func verifyReferences(_ store: PhoneStore) throws {
        try store.writer.read { db in
            let point = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM point JOIN marker ON marker.point_id = point.id
                JOIN pending_upload ON pending_upload.point_id = point.id
                JOIN outbox_operation op ON op.id = pending_upload.batch_id
                WHERE point.id = 1 AND point.t_ms = 1 AND marker.event = 'arrived'
                    AND op.id = 3 AND op.state = 'queued'
                """)
            let imported = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM point JOIN import_run ON import_run.id = point.import_id
                WHERE point.id = 8 AND import_run.token = 'fixture' AND upload_withdrawn = 1
                """)
            let ack = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM watch_ack WHERE install_id = 'fixture-watch' AND acked_seq = 8 AND committed_seq = 6
                """)
            let violations = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pragma_foreign_key_check")
            #expect(point == 1)
            #expect(imported == 1)
            #expect(ack == 1)
            #expect(violations == 0)
        }
    }

    /// Leaves a hot rollback journal at `path`: what a process killed while a migration commits (the system
    /// ended the launch) leaves behind. An open transaction's file and journal are copied from `scratch`, so the
    /// copy holds no lock, and the journal header is completed as SQLite completes it once synced, just before
    /// it writes the changed pages to the file. Apple's SQLite writes those pages only at commit, so a live
    /// journal still carries a zeroed header here and the header is written by hand.
    static func hotJournal(at path: String, from scratch: String) throws {
        try olderStore(at: scratch)
        let queue = try DatabaseQueue(path: scratch)
        try queue.inDatabase { db in
            try db.execute(sql: "BEGIN IMMEDIATE")
            try db.execute(sql: "DELETE FROM point")
            try db.execute(sql: "CREATE TABLE filler (b BLOB)")
            let files = FileManager.default
            for suffix in ["", "-journal"] {
                try files.copyItem(atPath: scratch + suffix, toPath: path + suffix)
            }
            try db.execute(sql: "ROLLBACK")
        }
        let journal = try #require(FileHandle(forUpdatingAtPath: path + "-journal"))
        defer { try? journal.close() }
        // The journal magic, then a record count of 0xffffffff: SQLite takes the count from the file size.
        try journal.seek(toOffset: 0)
        try journal.write(contentsOf: Data([0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7, 0xff, 0xff, 0xff, 0xff]))
    }

    @Test func aHotJournalLeftByAnInterruptedMigrationIsRecoveredByTheLaunchCheck() throws {
        let temporary = try TempDatabase(), scratch = try TempDatabase()
        try Self.hotJournal(at: temporary.path, from: scratch.path)
        let journal = temporary.path + "-journal"
        #expect(try Data(contentsOf: URL(fileURLWithPath: journal)).count > 0)
        var readOnly = Configuration()
        readOnly.readonly = true
        #expect(throws: DatabaseError.self, "the journal is hot: a read-only open cannot read past it") {
            try DatabaseQueue(path: temporary.path, configuration: readOnly).read { db in
                try Int.fetchOne(db, sql: "SELECT count(*) FROM point")
            }
        }

        // Every launch runs this check first: a read-only open could not roll the journal back and would fail.
        #expect(try PhoneStore.needsMigration(path: temporary.path), "the older store still has migrations pending")
        let journalLeft = (try? Data(contentsOf: URL(fileURLWithPath: journal)))?.count ?? 0
        #expect(journalLeft == 0, "the check rolled the journal back")
        let reopened = try temporary.open()
        #expect(try reopened.appliedMigrations() == Schema.migrationIdentifiers)
        #expect(try reopened.rowCount("point") == 1, "the interrupted transaction left nothing behind")
    }

    @Test func onlyAnExistingStoreWithMigrationsPendingNeedsMigration() throws {
        let temporary = try TempDatabase()
        #expect(try PhoneStore.needsMigration(path: temporary.path) == false, "a fresh install")
        #expect(!FileManager.default.fileExists(atPath: temporary.path), "the check creates nothing")
        try Self.olderStore(at: temporary.path)
        #expect(try PhoneStore.needsMigration(path: temporary.path))
        _ = try temporary.open()
        #expect(try PhoneStore.needsMigration(path: temporary.path) == false)
    }
}
