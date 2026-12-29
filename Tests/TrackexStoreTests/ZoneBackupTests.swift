import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// A vault in memory (one iCloud Keychain item shared by every phone that uses it), with switches for a failed
/// write, an unreadable item and another writer arriving between a read and the next write.
final class MemoryVault: ZoneSnapshotVault, @unchecked Sendable {
    private struct State {
        var snapshot: ZoneSnapshot?
        var unreadable: Data?
        var failWrites = false
        var writes = 0
        var afterNextLoad: (@Sendable () -> Void)?
        var beforeNextSave: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    init(_ snapshot: ZoneSnapshot? = nil) { state.withLock { $0.snapshot = snapshot } }

    var kept: ZoneSnapshot? { state.withLock { $0.snapshot } }
    var keptBytes: Data? { state.withLock { $0.unreadable } }
    var writes: Int { state.withLock { $0.writes } }
    func failWrites(_ value: Bool) { state.withLock { $0.failWrites = value } }
    func damage(_ bytes: Data) { state.withLock { $0.unreadable = bytes; $0.snapshot = nil } }
    /// Runs once, right after the next load returns: a Keychain sync landing between read and write.
    func afterNextLoad(_ body: @escaping @Sendable () -> Void) { state.withLock { $0.afterNextLoad = body } }
    /// Runs once, at the start of the next save, before anything is written.
    func beforeNextSave(_ body: @escaping @Sendable () -> Void) { state.withLock { $0.beforeNextSave = body } }
    func put(_ snapshot: ZoneSnapshot) { state.withLock { $0.snapshot = snapshot; $0.unreadable = nil } }

    func load() throws -> ZoneSnapshot? {
        let (snapshot, unreadable, hook) = state.withLock { state in
            defer { state.afterNextLoad = nil }
            return (state.snapshot, state.unreadable, state.afterNextLoad)
        }
        hook?()
        if unreadable != nil { throw ZoneSnapshotError.unreadable }
        return snapshot
    }

    func save(_ snapshot: ZoneSnapshot) throws {
        let hook = state.withLock { state in
            defer { state.beforeNextSave = nil }
            return state.beforeNextSave
        }
        hook?()
        try state.withLock {
            if $0.failWrites { throw CocoaError(.fileWriteUnknown) }
            $0.snapshot = snapshot
            $0.unreadable = nil
            $0.writes += 1
        }
    }
}

@Suite struct ZoneBackupStopTests {
    @Test func retiredBackupCannotSaveThroughAnEditOrSync() async throws {
        let store = try PhoneStore.inMemory()
        let vault = MemoryVault()
        let backup = ZoneBackup(store: store, vault: vault)
        backup.attach()
        try await store.zoneStore.save(backupZone("Before reset"))
        #expect(vault.writes == 1)

        backup.stop()
        try await store.zoneStore.save(backupZone("After stop", metresNorth: 500))
        backup.sync()

        #expect(try await store.zoneStore.zones().count == 2)
        #expect(vault.writes == 1, "a retired backup cannot repopulate the vault")
    }
}

/// What a publisher handed on, if anything.
final class PublishedZones: @unchecked Sendable {
    private let lock = NSLock()
    private var zones: [Zone]?

    var value: [Zone]? { lock.withLock { zones } }
    func set(_ value: [Zone]) { lock.withLock { zones = value } }
}

func backupZone(_ name: String, metresNorth: Double = 0) -> Zone {
    Zone(id: UUID(), name: name, circle: ZoneCircle(
        centre: Coordinate(latitude: north(metresNorth), longitude: baseLon), radiusMetres: 100))
}

/// A store an earlier build created (DEC-062): never a fresh install, so it never waits for its zones.
func upgradedStore() throws -> PhoneStore {
    let queue = try DatabaseQueue()
    try Schema.migrator.migrate(queue, upTo: "0015-import-undo")
    return try PhoneStore(writer: queue, clock: { Date() }, zoneFilter: ZoneFilter(), fault: nil)
}

/// Per-zone versions, tombstones and apply in the phone store (DEC-061).
@Suite struct ZoneRecordStoreTests {
    @Test func saveAndRemoveRaiseTheZonesOwnVersionAndRemoveLeavesATombstone() async throws {
        let store = try PhoneStore.inMemory()
        let zones = store.zoneStore
        #expect(try zones.snapshot().isEmpty)
        let a = backupZone("A"), b = backupZone("B", metresNorth: 500)
        try await zones.save(a)
        try await zones.save(b)
        var moved = a
        moved.circle.radiusMetres = 200
        try await zones.save(moved)
        #expect(try zones.snapshot().record(a.id)?.version == 2)
        #expect(try zones.snapshot().record(b.id)?.version == 1)
        try await zones.remove(id: a.id)
        let after = try zones.snapshot()
        #expect(after.record(a.id)?.deleted == true && after.record(a.id)?.version == 3)
        #expect(after.zones == [b])
        #expect(try await zones.zones() == [b])
    }

    @Test func aFailedSaveLeavesNothing() async throws {
        let store = try PhoneStore.inMemory()
        var bad = backupZone("A")
        bad.circle.radiusMetres = 1
        await #expect(throws: (any Error).self) { try await store.zoneStore.save(bad) }
        #expect(try store.zoneStore.snapshot().isEmpty)
    }

    @Test func applyTakesOnlyWinningRecordsAndFiresUpdates() async throws {
        let store = try PhoneStore.inMemory()
        let zones = store.zoneStore
        let a = backupZone("A")
        try await zones.save(a)
        try await zones.save(a)
        var updates = zones.updates().makeAsyncIterator()
        _ = await updates.next()
        let b = backupZone("B", metresNorth: 500)
        var renamed = a
        renamed.name = "older"
        let incoming = ZoneSnapshot(records: [
            ZoneRecord(zone: renamed, version: 1, modifiedMs: 9), ZoneRecord(zone: b, version: 1, modifiedMs: 9)
        ])
        let added = try zones.apply(incoming)
        #expect(added == [b.circle])
        #expect(Set(try await zones.zones()) == [a, b])
        #expect(Set(await updates.next() ?? []) == [a, b])
    }

    @Test func applyRefusesAnInvalidRadiusAndChangesNothing() async throws {
        let store = try PhoneStore.inMemory()
        let a = backupZone("A")
        try await store.zoneStore.save(a)
        var bad = ZoneRecord(zone: backupZone("B"), version: 1, modifiedMs: 1)
        bad.radiusM = 1
        #expect(throws: (any Error).self) { try store.zoneStore.apply(ZoneSnapshot(records: [bad])) }
        #expect(try await store.zoneStore.zones() == [a])
    }

    @Test func migrationGivesExistingZonesVersionOne() throws {
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: "0015-import-undo")
        try queue.write { db in
            try db.execute(sql: "INSERT INTO zone (id, name, lat, lon, radius_m) VALUES (?, 'Z', ?, ?, 100)",
                           arguments: [UUID().uuidString, baseLat, baseLon])
        }
        try Schema.migrator.migrate(queue)
        let snapshot = try queue.read { db in try GRDBZoneStore.snapshot(db) }
        #expect(snapshot.records.map(\.version) == [1])
    }

    /// Test builds of 662bdb2 and 12199ce recorded `0016-zone-meta`; the renamed migration opens both.
    @Test(arguments: [false, true])
    func theRenamedMigrationOpensAStoreFromAnEarlierTestBuild(hadVersionColumns: Bool) throws {
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: "0015-import-undo")
        try queue.write { db in
            if hadVersionColumns {
                try db.execute(sql: """
                    ALTER TABLE zone ADD COLUMN version INTEGER NOT NULL DEFAULT 1;
                    ALTER TABLE zone ADD COLUMN modified_ms INTEGER NOT NULL DEFAULT 0;
                    CREATE TABLE zone_tombstone (id TEXT PRIMARY KEY, version INTEGER NOT NULL, modified_ms INTEGER NOT NULL);
                    """)
            } else {
                try db.execute(sql: "CREATE TABLE zone_meta (id INTEGER PRIMARY KEY CHECK (id = 1), revision INTEGER NOT NULL)")
            }
            try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('0016-zone-meta')")
            try db.execute(sql: "INSERT INTO zone (id, name, lat, lon, radius_m) VALUES (?, 'Z', ?, ?, 100)",
                           arguments: [UUID().uuidString, baseLat, baseLon])
        }
        let store = try PhoneStore(writer: queue, clock: { Date() }, zoneFilter: ZoneFilter(), fault: nil)
        #expect(try store.zoneStore.snapshot().records.map(\.version) == [1])
        #expect(try !store.isFreshInstall())
    }
}

/// The backup: read, merge, write; edits saved to the item before the local apply; the settled gate (DEC-061, DEC-062).
@Suite struct ZoneBackupTests {
    @Test func aFreshInstallWithNoSnapshotWritesNothingAndIsNotSettled() throws {
        let owners = BackupOwners()
        let vault = MemoryVault()
        let (_, backup) = try owners.phone(vault)
        #expect(vault.kept == nil && vault.writes == 0)
        #expect(backup.status.backup == .empty && !backup.settled)
    }

    @Test func anExistingPhoneWritesItsZonesAndIsSettled() async throws {
        let owners = BackupOwners()
        let store = try upgradedStore()
        try await store.zoneStore.save(backupZone("A"))
        let vault = MemoryVault()
        let (_, backup) = try owners.phone(vault, store: store)
        #expect(vault.kept == (try store.zoneStore.snapshot()))
        #expect(backup.status == .init(backup: .saved, settled: true, zoneCount: 1))
    }

    /// The review's restore: a pre-update backup holds a 5 km zone centred at 85 N. It is kept (store and item)
    /// but inactive: no zone list, clip or filter applies it, and Diagnostics counts it.
    @Test func aRestoredZoneCentredBeyond84DegreesIsKeptButInactive() async throws {
        let owners = BackupOwners()
        let polar = Zone(id: UUID(), name: "Pole", circle: ZoneCircle(
            centre: Coordinate(latitude: 85, longitude: 0), radiusMetres: 5000))
        let home = backupZone("Home")
        let vault = MemoryVault(ZoneSnapshot(records: [
            ZoneRecord(zone: polar, version: 1, modifiedMs: 1), ZoneRecord(zone: home, version: 1, modifiedMs: 1)
        ]))
        let (store, backup) = try owners.phone(vault)
        #expect(try await store.zoneStore.zones() == [home])
        #expect(try store.zoneStore.snapshot().record(polar.id)?.zone == polar)
        #expect(vault.kept?.record(polar.id)?.zone == polar)
        #expect(backup.status.zoneCount == 2)
        #expect(backup.status.inactiveZoneCount == 1)
    }

    /// The review's sequence on two phones sharing the item: A deletes X, B edits Y from its stale list twice.
    @Test func twoPhonesNeitherResurrectADeletionNorLoseAnEdit() async throws {
        let owners = BackupOwners()
        let vault = MemoryVault()
        let x = backupZone("X"), y = backupZone("Y", metresNorth: 800)
        let ownersA = BackupOwners()
        let (storeA, _) = try ownersA.phone(vault)
        try await storeA.zoneStore.save(x)
        try await storeA.zoneStore.save(y)
        let (storeB, backupB) = try owners.phone(vault)
        #expect(Set(try await storeB.zoneStore.zones()) == [x, y])
        try await storeA.zoneStore.remove(id: x.id)
        var y2 = y
        y2.name = "Y2"
        try await storeB.zoneStore.save(y2)
        y2.name = "Y3"
        try await storeB.zoneStore.save(y2)
        // A relaunches (or foregrounds) and B syncs again: both converge on the same list.
        ownersA.release()
        let (_, backupA) = try ownersA.phone(vault, store: storeA)
        backupB.sync()
        backupA.sync()
        #expect(try await storeA.zoneStore.zones() == [y2])
        #expect(try await storeB.zoneStore.zones() == [y2])
        #expect(vault.kept?.zones == [y2] && vault.kept?.record(x.id)?.deleted == true)
    }

    /// Another phone's write lands between this phone's read and write; the next write of either side restores it.
    @Test func aSyncBetweenReadAndWriteConvergesOnTheNextWrite() async throws {
        let owners = BackupOwners()
        let vault = MemoryVault()
        let (storeA, backupA) = try owners.phone(vault)
        let a = backupZone("A"), b = backupZone("B", metresNorth: 900)
        let storeB = try PhoneStore.inMemory()
        try await storeB.zoneStore.save(b)
        let backupB = ZoneBackup(store: storeB, vault: vault, noZonesConfirmed: { false })
        backupB.attach()
        vault.afterNextLoad {
            // B's pending local edit reaches the item after A's read, before A can write.
            #expect(backupB.sync().backup == .saved)
            #expect(vault.kept?.zones == [b])
        }
        try await storeA.zoneStore.save(a)
        #expect(try await storeB.zoneStore.zones() == [b])
        #expect(vault.kept?.zones == [a])
        backupB.sync()
        backupA.sync()
        #expect(Set(try await storeA.zoneStore.zones()) == [a, b])
        #expect(Set(try await storeB.zoneStore.zones()) == [a, b])
        #expect(Set(vault.kept?.zones ?? []) == [a, b])
    }

    /// The edit is in the item before SQLite commits: deleting the app right after a delete keeps the zone deleted.
    @Test func aDeletionSurvivesAnImmediateReinstall() async throws {
        let owners = BackupOwners()
        let vault = MemoryVault()
        let gone = backupZone("Gone"), kept = backupZone("Kept", metresNorth: 700)
        let (store, _) = try owners.phone(vault)
        try await store.zoneStore.save(gone)
        try await store.zoneStore.save(kept)
        try await store.zoneStore.remove(id: gone.id)
        owners.release()
        let (reinstalled, backup) = try owners.phone(vault)
        #expect(try await reinstalled.zoneStore.zones() == [kept])
        #expect(backup.settled)
    }

    @Test func aFailedBackupWriteStillCommitsTheDeletionAndIsRetriedBeforeAReinstall() async throws {
        let owners = BackupOwners()
        let vault = MemoryVault()
        let gone = backupZone("Gone"), kept = backupZone("Kept", metresNorth: 700)
        do {
            let (store, backup) = try owners.phone(vault)
            try await store.zoneStore.save(gone)
            try await store.zoneStore.save(kept)
            vault.failWrites(true)
            try await store.zoneStore.remove(id: gone.id)
            #expect(try await store.zoneStore.zones() == [kept])
            #expect(backup.status.backup == .notSaved(reason: "the backup could not be saved"))
            #expect(vault.kept?.zones.count == 2)
            // The retry (foreground or timer) saves it; a reinstall afterwards keeps the deletion.
            vault.failWrites(false)
            #expect(backup.sync().backup == .saved)
        }
        owners.release()
        let (reinstalled, _) = try owners.phone(vault)
        #expect(try await reinstalled.zoneStore.zones() == [kept])
    }

    @Test func editsAndRepeatedSyncPreserveAnUnreadableItemAndKeepLocalZones() async throws {
        let owners = BackupOwners()
        let vault = MemoryVault()
        let garbage = Data("not a snapshot".utf8)
        vault.damage(garbage)
        let store = try upgradedStore()
        try await store.zoneStore.save(backupZone("A"))
        let (_, backup) = try owners.phone(vault, store: store)
        #expect(backup.status.backup == .unreadable && backup.settled)
        try await store.zoneStore.save(backupZone("B", metresNorth: 400))
        #expect(backup.sync().backup == .unreadable)
        #expect(backup.sync().backup == .unreadable)
        #expect(vault.keptBytes == garbage && vault.writes == 0)
        #expect(try await store.zoneStore.zones().count == 2)
    }

    @Test func anUnreadableItemWithAnEmptyStoreIsNotSettled() throws {
        let owners = BackupOwners()
        let vault = MemoryVault()
        vault.damage(Data("x".utf8))
        let (_, backup) = try owners.phone(vault)
        #expect(backup.status == .init(backup: .unreadable, settled: false, zoneCount: 0))
    }

    @Test func noZonesToRestoreSettles() throws {
        let owners = BackupOwners()
        let (_, backup) = try owners.phone(MemoryVault(), noZones: true)
        #expect(backup.settled)
    }

    /// A snapshot that arrives after launch is adopted and releases the waiters; stored points are never touched.
    @Test func aLateSnapshotIsAdoptedAndReleasesWithoutTouchingPoints() async throws {
        let owners = BackupOwners()
        let vault = MemoryVault()
        let (store, backup) = try owners.phone(vault)
        #expect(!backup.settled)
        let released = PublishedZones()
        let waiter = Task {
            await backup.waitUntilSettled()
            released.set(try await store.zoneStore.zones())
        }
        _ = try await store.pointSink.commit(
            [makePoint(0), makePoint(10, metresNorth: 20), makePoint(20, metresNorth: 5000)], origin: .phone, endOfStream: true)
        backup.sync()
        try await Task.sleep(for: .milliseconds(30))
        #expect(released.value == nil)
        let home = backupZone("Home")
        vault.put(ZoneSnapshot(records: [ZoneRecord(zone: home, version: 3, modifiedMs: 1)]))
        #expect(backup.sync().settled)
        try await waiter.value
        #expect(released.value == [home])
        #expect(try store.rowCount("point") == 3)
        #expect(vault.writes == 0)
    }
}
