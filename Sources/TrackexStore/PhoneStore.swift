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

    /// The data-protection class of the store's folder, file and journal (item 10C), set explicitly instead of
    /// inherited: readable after the first unlock since boot, so background recording and uploads can write while
    /// the phone is locked. Never `.complete`, which would make every locked-phone write fail.
    public static let fileProtection = FileProtectionType.completeUntilFirstUserAuthentication

    /// Opens (creating when absent) the database file and applies pending migrations.
    public convenience init(path: String, clock: @escaping @Sendable () -> Date = { Date() }) throws {
        Self.protect(directoryOf: path)
        try self.init(writer: DatabaseQueue(path: path), clock: clock, zoneFilter: ZoneFilter(), fault: nil)
        Self.protect(databaseAt: path)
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

    init(
        writer: DatabaseQueue, clock: @escaping @Sendable () -> Date, zoneFilter: any ZoneFiltering,
        fault: (@Sendable (StoreStep) throws -> Void)?
    ) throws {
        self.writer = writer
        self.clock = clock
        self.zoneFilter = zoneFilter
        self.fault = fault
        let before = try writer.read { db in try Schema.migrator.appliedMigrations(db) }
        try Schema.migrator.migrate(writer)
        if !before.isEmpty, !before.contains(Schema.zoneRecordsMigration) {
            // Upgraded now (DEC-062): an earlier build's store is never a fresh install, even an empty one.
            try writer.write { db in try db.execute(sql: "UPDATE zone_restore SET created_empty = 0") }
        }
        try writer.write { db in try ZoneCoverage.scrub(db) }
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
        try self.init(writer: DatabaseQueue(path: path), clock: clock, zoneFilter: ZoneFilter(), fault: fault)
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

extension Date {
    var storeMilliseconds: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }

    init(storeMilliseconds ms: Int64) { self.init(timeIntervalSince1970: Double(ms) / 1000) }
}

func validateRadius(_ radius: Double) throws {
    guard radius.isFinite, Contract.circleRadiusRange.contains(radius) else {
        throw StoreError.radiusOutOfRange(radius)
    }
}
