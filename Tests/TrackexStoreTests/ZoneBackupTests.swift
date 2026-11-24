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
        try state.withLock {
            if $0.failWrites { throw CocoaError(.fileWriteUnknown) }
            $0.snapshot = snapshot
            $0.unreadable = nil
            $0.writes += 1
        }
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

/// The store's edit hook holds its backup weakly (the app keeps it for the process); tests keep theirs here.
let livingBackups = Mutex<[ZoneBackup]>([])

/// A store an earlier build created (DEC-062): never a fresh install, so it never waits for its zones.
func upgradedStore() throws -> PhoneStore {
    let queue = try DatabaseQueue()
    try Schema.migrator.migrate(queue, upTo: "0015-import-undo")
    return try PhoneStore(writer: queue, clock: { Date() }, zoneFilter: ZoneFilter(), fault: nil)
}

/// A phone: its own store and backup over the shared vault, the hook attached, launched once.
func phone(_ vault: MemoryVault, store: PhoneStore? = nil, noZones: Bool = false) throws -> (PhoneStore, ZoneBackup) {
    let store = try store ?? PhoneStore.inMemory()
    let backup = ZoneBackup(store: store, vault: vault, noZonesConfirmed: { noZones })
    backup.attach()
    backup.sync()
    livingBackups.withLock { $0.append(backup) }
    return (store, backup)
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
        let vault = MemoryVault()
        let (_, backup) = try phone(vault)
        #expect(vault.kept == nil && vault.writes == 0)
        #expect(backup.status.backup == .empty && !backup.settled)
    }

    @Test func anExistingPhoneWritesItsZonesAndIsSettled() async throws {
        let store = try upgradedStore()
        try await store.zoneStore.save(backupZone("A"))
        let vault = MemoryVault()
        let (_, backup) = try phone(vault, store: store)
        #expect(vault.kept == (try store.zoneStore.snapshot()))
        #expect(backup.status == .init(backup: .saved, settled: true, zoneCount: 1))
    }

    /// The review's sequence on two phones sharing the item: A deletes X, B edits Y from its stale list twice.
    @Test func twoPhonesNeitherResurrectADeletionNorLoseAnEdit() async throws {
        let vault = MemoryVault()
        let x = backupZone("X"), y = backupZone("Y", metresNorth: 800)
        let (storeA, _) = try phone(vault)
        try await storeA.zoneStore.save(x)
        try await storeA.zoneStore.save(y)
        let (storeB, backupB) = try phone(vault)
        #expect(Set(try await storeB.zoneStore.zones()) == [x, y])
        try await storeA.zoneStore.remove(id: x.id)
        var y2 = y
        y2.name = "Y2"
        try await storeB.zoneStore.save(y2)
        y2.name = "Y3"
        try await storeB.zoneStore.save(y2)
        // A relaunches (or foregrounds) and B syncs again: both converge on the same list.
        let (_, backupA) = try phone(vault, store: storeA)
        backupB.sync()
        backupA.sync()
        #expect(try await storeA.zoneStore.zones() == [y2])
        #expect(try await storeB.zoneStore.zones() == [y2])
        #expect(vault.kept?.zones == [y2] && vault.kept?.record(x.id)?.deleted == true)
    }

    /// Another phone's write lands between this phone's read and write; the next write of either side restores it.
    @Test func aSyncBetweenReadAndWriteConvergesOnTheNextWrite() async throws {
        let vault = MemoryVault()
        let (storeA, backupA) = try phone(vault)
        let (storeB, backupB) = try phone(vault)
        let a = backupZone("A"), b = backupZone("B", metresNorth: 900)
        let other = vault.kept
        vault.afterNextLoad {
            // B's edit reaches the item just after A read it.
            Task { try? await storeB.zoneStore.save(b) }
            for _ in 0..<500 where vault.kept == other { usleep(1000) }
        }
        try await storeA.zoneStore.save(a)
        for _ in 0..<500 where try await storeB.zoneStore.zones().isEmpty { try await Task.sleep(for: .milliseconds(2)) }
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
        let vault = MemoryVault()
        let gone = backupZone("Gone"), kept = backupZone("Kept", metresNorth: 700)
        let (store, _) = try phone(vault)
        try await store.zoneStore.save(gone)
        try await store.zoneStore.save(kept)
        try await store.zoneStore.remove(id: gone.id)
        let (reinstalled, backup) = try phone(vault)
        #expect(try await reinstalled.zoneStore.zones() == [kept])
        #expect(backup.settled)
    }

    @Test func aFailedBackupWriteStillCommitsTheDeletionAndIsRetriedBeforeAReinstall() async throws {
        let vault = MemoryVault()
        let gone = backupZone("Gone"), kept = backupZone("Kept", metresNorth: 700)
        let (store, backup) = try phone(vault)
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
        let (reinstalled, _) = try phone(vault)
        #expect(try await reinstalled.zoneStore.zones() == [kept])
    }

    @Test func anUnreadableItemIsNeverOverwrittenUntilTheOwnerReplacesIt() async throws {
        let vault = MemoryVault()
        let garbage = Data("not a snapshot".utf8)
        vault.damage(garbage)
        let store = try upgradedStore()
        try await store.zoneStore.save(backupZone("A"))
        let (_, backup) = try phone(vault, store: store)
        #expect(backup.status.backup == .unreadable && backup.settled)
        try await store.zoneStore.save(backupZone("B", metresNorth: 400))
        backup.sync()
        #expect(vault.keptBytes == garbage && vault.writes == 0)
        #expect(backup.replaceBackup().backup == .saved)
        #expect(vault.kept?.zones.count == 2)
    }

    @Test func anUnreadableItemWithAnEmptyStoreIsNotSettled() throws {
        let vault = MemoryVault()
        vault.damage(Data("x".utf8))
        let (_, backup) = try phone(vault)
        #expect(backup.status == .init(backup: .unreadable, settled: false, zoneCount: 0))
    }

    @Test func noZonesToRestoreSettles() throws {
        let (_, backup) = try phone(MemoryVault(), noZones: true)
        #expect(backup.settled)
    }

    /// A snapshot that arrives after launch is adopted and releases the waiters; stored points are never touched.
    @Test func aLateSnapshotIsAdoptedAndReleasesWithoutTouchingPoints() async throws {
        let vault = MemoryVault()
        let (store, backup) = try phone(vault)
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

/// #31 and #32: a stale owner confirmation and a failed local adoption never lose a record from the item.
@Suite struct ZoneBackupStaleStateTests {
    /// An upgraded (settled) store whose zone apply fails whenever `fail()` says so.
    private func faultingStore(_ fail: @escaping @Sendable () -> Bool) throws -> PhoneStore {
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: "0015-import-undo")
        return try PhoneStore(writer: queue, clock: { Date() }, zoneFilter: ZoneFilter(), fault: { step in
            guard step == .zoneRecordsApplied, fail() else { return }
            throw CocoaError(.fileWriteUnknown)
        })
    }

    @Test func aReplaceConfirmedWhileUnreadableKeepsARecordThatArrivedMeanwhile() async throws {
        let vault = MemoryVault()
        vault.damage(Data("not a snapshot".utf8))
        let store = try upgradedStore()
        let mine = backupZone("Mine")
        try await store.zoneStore.save(mine)
        let (_, backup) = try phone(vault, store: store)
        #expect(backup.status.backup == .unreadable)
        // The owner is looking at the confirmation when a readable copy with another phone's zone arrives.
        let theirs = backupZone("Theirs", metresNorth: 600)
        vault.put(ZoneSnapshot(records: [ZoneRecord(zone: theirs, version: 1, modifiedMs: 1)]))
        #expect(backup.replaceBackup().backup == .saved)
        #expect(Set(vault.kept?.zones ?? []) == [mine, theirs])
        #expect(Set(try await store.zoneStore.zones()) == [mine, theirs])
    }

    @Test func aFailedAdoptionDuringAnEditIsRetriedAfterTheEditCommits() async throws {
        let armed = Mutex(false)
        let store = try faultingStore { armed.withLock { value in defer { value = false }; return value } }
        let vault = MemoryVault()
        let (_, backup) = try phone(vault, store: store)
        #expect(backup.settled && backup.status.backup == .empty)
        let remote = backupZone("Remote", metresNorth: 800)
        vault.put(ZoneSnapshot(records: [ZoneRecord(zone: remote, version: 1, modifiedMs: 1)]))
        armed.withLock { $0 = true }
        let edit = backupZone("Edit")
        try await store.zoneStore.save(edit)
        #expect(try await store.zoneStore.zones() == [edit])
        // The retry timer skips only a settled phone whose item is saved, empty or unreadable.
        guard case .notSaved = backup.status.backup else {
            Issue.record("the retry timer would skip the unmerged record: \(backup.status.backup)")
            return
        }
        backup.sync()
        #expect(Set(try await store.zoneStore.zones()) == [edit, remote])
    }
}
