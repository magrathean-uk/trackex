import Foundation
import GRDB
import TrackexCore

public enum StoreError: Error, Sendable, Equatable {
    /// A watch batch sequence below 1 (interface 7 starts at 1).
    case invalidSequence(Int)
    /// A zone or delete-area radius outside `Contract.circleRadiusRange`.
    case radiusOutOfRange(Double)
    /// A zone centred beyond `ZoneCircle.maxZoneCentreLatitude`, near where the map cannot clip it out.
    case zoneBeyondMapLatitudes
    /// A batch limit below 1 or above `Contract.maxOverlandFeatures`.
    case invalidBatchLimit(Int)
    /// The operation does not exist or is not in a state that allows the change.
    case operationNotAvailable(Int64)
    /// The import run was undone; nothing more is stored under it.
    case importUndone
    /// The zones or deletions changed since the import preview the commit was bound to; nothing was written.
    case rulesChanged
    case mixedInputAdmission(Int64)
    case invalidInputAttempt
    case inputAttemptChanged(Int64)
}

/// Points in each write transaction where a test can abort it (see `CrashSafetyTests`).
enum StoreStep: String, Sendable, CaseIterable {
    // PointSink.commit, in order.
    case batchChecked, zonesApplied, tombstonesApplied, pointsWritten, markersWritten
    case pendingRowsWritten, filterStateWritten, batchRecorded, ackedSeqWritten
    // PointSink.commit of a watch batch above a gap.
    case batchHeld
    // Local deletion, in order.
    case matchingPointsDeleted, unsentBatchesPruned, deleteOperationQueued, tombstoneWritten
    // Zone records applied from a merged snapshot, just before the transaction commits.
    case zoneRecordsApplied

    static let commitSteps: [StoreStep] = [
        .batchChecked, .zonesApplied, .tombstonesApplied, .pointsWritten, .markersWritten,
        .pendingRowsWritten, .filterStateWritten, .batchRecorded, .ackedSeqWritten
    ]
    static let deletionSteps: [StoreStep] = [
        .matchingPointsDeleted, .unsentBatchesPruned, .deleteOperationQueued, .tombstoneWritten
    ]
}

/// The phone's single GRDB database (interface 8): points, markers, zones, pending-upload rows,
/// outbox operations, permanent tombstones, watch acknowledgement state per install, per-stream
/// zone filter state, the Health route anchor and imported route UUIDs.
///
/// Every public write is one transaction. `pointSink` is the only way points enter the store.
public final class PhoneStore: Sendable {
    let writer: DatabaseQueue
    let clock: @Sendable () -> Date
    let zoneFilter: any ZoneFiltering
    let fault: (@Sendable (StoreStep) throws -> Void)?
    /// Runs every zone edit when the zone backup is attached (DEC-062): the backup reads the Keychain, writes the
    /// merged snapshot there and then applies it in a short transaction. Unset, edits only touch the store.
    public let zoneEditHook = ZoneEditHook()
    let rulesRevision = RulesRevisionMemory()

    /// The data-protection class of the store's folder, file and journal (item 10C), set explicitly instead of
    /// inherited: readable after the first unlock since boot, so background recording and uploads can write while
    /// the phone is locked. Never `.complete`, which would make every locked-phone write fail.
    public static let fileProtection = FileProtectionType.completeUntilFirstUserAuthentication

    /// Opens (creating when absent) the database file and applies pending migrations. A large history can take
    /// many seconds to migrate, so the app calls this off the main actor (`ShellLauncher`).
    public convenience init(path: String, clock: @escaping @Sendable () -> Date = { Date() }) throws {
        try self.init(path: path, clock: clock, migrationCommit: nil)
    }

    /// As `init(path:clock:)`, with `migrationCommit` called inside each migration transaction that changes the
    /// database, just before it commits, with the number of such commits before it. For tests only: a hook that
    /// waits makes a slow migration, and one that throws rolls that migration back and fails the open.
    public convenience init(
        path: String, clock: @escaping @Sendable () -> Date = { Date() },
        migrationCommit: (@Sendable (Int) throws -> Void)?
    ) throws {
        Self.protect(directoryOf: path)
        try self.init(
            writer: DatabaseQueue(path: path, configuration: Self.configuration()), clock: clock, zoneFilter: ZoneFilter(), fault: nil,
            migrationCommit: migrationCommit)
        Self.protect(databaseAt: path)
    }

    /// True when a store exists at `path` and opening it will run a migration: the launch then says it is
    /// updating the history. False for a missing file (a fresh install migrates an empty store at once).
    /// Creates nothing; throws when the file cannot be read (before the first unlock). Opens an existing file
    /// writable, never read-only: a launch killed inside a migration leaves a hot rollback journal, which only a
    /// writable connection can roll back (a read-only one fails with `SQLITE_READONLY_ROLLBACK` on stock SQLite,
    /// launch after launch), so the check recovers the file first and then reads the applied migrations.
    public static func needsMigration(path: String) throws -> Bool {
        guard FileManager.default.fileExists(atPath: path) else { return false }
        let queue = try DatabaseQueue(path: path)
        return try queue.read { db in try !Schema.migrator.hasCompletedMigrations(db) }
    }

    /// Sets `fileProtection` on the folder first, so the file and every journal SQLite creates later inherit it.
    /// A failure is ignored: the class asked for is also the system default, so the store stays readable as before.
    static func protect(directoryOf path: String) {
        #if os(iOS) || os(watchOS)
        let directory = (path as NSString).deletingLastPathComponent
        try? FileManager.default.setAttributes([.protectionKey: fileProtection], ofItemAtPath: directory)
        #endif
    }

    /// Sets `fileProtection` on the database file and any journal present, for a store created by an older build.
    static func protect(databaseAt path: String) {
        #if os(iOS) || os(watchOS)
        for file in [path, path + "-journal", path + "-wal", path + "-shm"] where FileManager.default.fileExists(atPath: file) {
            try? FileManager.default.setAttributes([.protectionKey: fileProtection], ofItemAtPath: file)
        }
        #endif
    }

    /// A private in-memory database, for previews and tests.
    public static func inMemory(clock: @escaping @Sendable () -> Date = { Date() }) throws -> PhoneStore {
        try PhoneStore(writer: DatabaseQueue(), clock: clock, zoneFilter: ZoneFilter(), fault: nil)
    }

    /// Closes the SQLite connection even if a view or an old service still holds the store.
    public func close() throws { try writer.close() }

    init(
        writer: DatabaseQueue, clock: @escaping @Sendable () -> Date, zoneFilter: any ZoneFiltering,
        fault: (@Sendable (StoreStep) throws -> Void)?, migrationCommit: (@Sendable (Int) throws -> Void)? = nil
    ) throws {
        self.writer = writer
        self.clock = clock
        self.zoneFilter = zoneFilter
        self.fault = fault
        let before = try writer.read { db in try Schema.migrator.appliedMigrations(db) }
        // An earlier build's store is never a fresh install, even an empty one (DEC-062); the migration records it. A
        // first install cut off part way is still one.
        let migrator = try Schema.migrator(opening: writer)
        if let migrationCommit {
            let observer = MigrationCommitObserver(hook: migrationCommit)
            writer.add(transactionObserver: observer, extent: .observerLifetime)
            defer { writer.remove(transactionObserver: observer) }
            try migrator.migrate(writer)
        } else {
            try migrator.migrate(writer)
        }
        try rulesRevision.follow(writer)
        try writer.write { db in try ZoneCoverage.scrub(db) }
        // Each on its own, so a held batch that cannot be read or written never keeps the store from opening. An
        // earlier build left the positions of a deleted day in the filter states and held batches.
        try? writer.write { db in
            let days = try Tombstone.fetchAll(db).filter { !$0.isArea }
            try FilterStateRows.dropCovered(by: days, db)
            try HeldBatchRows.dropCovered(by: days, db)
        }
        let sink = pointSink
        let nowMs = clock().storeMilliseconds
        try? writer.write { db in try sink.releaseOverdue(nowMs: nowMs, db) }
        Self.overwriteFreeSpace(writer, createdNow: before.isEmpty)
    }

    /// True for a store this build created empty (DEC-062) that has not adopted a zone snapshot since: the only
    /// kind that waits for its zones.
    public func isFreshInstall() throws -> Bool {
        try writer.read { db in try Bool.fetchOne(db, sql: "SELECT created_empty FROM zone_restore WHERE id = 1") ?? false }
    }

    /// Keeps an adopted zone snapshot (N22 fix 3): a relaunch no longer waits for the zones.
    public func markZonesAdopted() throws {
        try writer.write { db in try Self.markZonesAdopted(db) }
    }

    static func markZonesAdopted(_ db: Database) throws {
        try db.execute(sql: "UPDATE zone_restore SET created_empty = 0")
    }

    /// The `PointSink` over this store.
    public var pointSink: GRDBPointSink { GRDBPointSink(store: self) }

    public func pointSink(
        managedInputPosition: @escaping @Sendable () async -> HubRecoveryPosition?
    ) -> GRDBPointSink {
        GRDBPointSink(store: self, managedInputAcceptance: {
            await managedInputPosition().map { HubInputAcceptance(position: $0) }
        })
    }

    public func pointSink(
        managedInputAcceptance: @escaping @Sendable () async -> HubInputAcceptance?
    ) -> GRDBPointSink {
        GRDBPointSink(store: self, managedInputAcceptance: managedInputAcceptance)
    }

    /// The `ZoneStoring` over this store.
    public var zoneStore: GRDBZoneStore { GRDBZoneStore(store: self) }

    /// True when nothing was ever recorded or queued here: no points, outbox rows, pending uploads, held watch
    /// batches, import runs, deletions or zones. Sample data (item 12G) may be entered only then.
    public func holdsNothingRecorded() async throws -> Bool {
        try await writer.read { db in
            let tables = ["point", "outbox_operation", "pending_upload", "watch_held", "import_run", "tombstone", "zone"]
            for table in tables where try Int.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM \(table))") == 1 {
                return false
            }
            return true
        }
    }

    func step(_ s: StoreStep) throws {
        try fault?(s)
    }

    // MARK: Inspection for tests

    /// Opens a database file with an abort hook called at each `StoreStep`.
    convenience init(path: String, clock: @escaping @Sendable () -> Date, fault: (@Sendable (StoreStep) throws -> Void)?) throws {
        try self.init(
            writer: DatabaseQueue(path: path, configuration: Self.configuration()), clock: clock, zoneFilter: ZoneFilter(),
            fault: fault)
    }

    /// Migration identifiers already applied, in order.
    func appliedMigrations() throws -> [String] {
        try writer.read { db in try Schema.migrator.appliedMigrations(db) }
    }

    func tableNames() throws -> Set<String> {
        try writer.read { db in
            Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"))
        }
    }

    /// Row count of one of the store's own tables (the name is never caller data).
    func rowCount(_ table: String) throws -> Int {
        try writer.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") ?? 0 }
    }

    /// The persisted filter state of a stream, as stored bytes; nil when the stream has none.
    func filterStateBytes(_ origin: PointOrigin) throws -> Data? {
        try writer.read { db in
            try Data.fetchOne(
                db, sql: "SELECT state FROM filter_state WHERE stream = ?", arguments: [GRDBPointSink.streamKey(origin)])
        }
    }
}

/// Calls a test hook just before each changing transaction commits; a throw rolls that transaction back.
private final class MigrationCommitObserver: TransactionObserver, @unchecked Sendable {
    let hook: @Sendable (Int) throws -> Void
    private var changed = false
    private var commits = 0

    init(hook: @escaping @Sendable (Int) throws -> Void) { self.hook = hook }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
    func databaseDidChange(with event: DatabaseEvent) { changed = true }

    func databaseWillCommit() throws {
        guard changed else { return }
        changed = false
        let index = commits
        commits += 1
        try hook(index)
    }

    func databaseDidCommit(_ db: Database) {}
    func databaseDidRollback(_ db: Database) { changed = false }
}

extension Date {
    var storeMilliseconds: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }

    init(storeMilliseconds ms: Int64) { self.init(timeIntervalSince1970: Double(ms) / 1000) }
}

func validateRadius(_ radius: Double) throws {
    guard radius.isFinite, Contract.circleRadiusRange.contains(radius) else {
        throw StoreError.radiusOutOfRange(radius)
    }
}
