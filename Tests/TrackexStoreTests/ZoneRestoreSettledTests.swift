import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// DEC-062: only a fresh install waits for its zones; an edit's version beats the item's copy; the Keychain is
/// used outside the store's transactions and the settled state is released only after a commit.
@Suite struct ZoneRestoreSettledTests {
    /// DEC-062: only a store this build created empty waits; an upgraded store is settled at once, zones or not.
    @Test func anUpgradedStoreWithoutZonesIsSettledAtOnce() throws {
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: "0015-import-undo")
        let store = try PhoneStore(writer: queue, clock: { Date() }, zoneFilter: ZoneFilter(), fault: nil)
        #expect(try !store.isFreshInstall())
        let (_, backup) = try phone(MemoryVault(), store: store)
        #expect(backup.status == .init(backup: .empty, settled: true, zoneCount: 0))
    }

    @Test func aFreshStoreStaysUnsettledAcrossRelaunchesUntilTheOwnerChooses() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("trackex.sqlite").path
        let vault = MemoryVault()
        #expect(try PhoneStore(path: path).isFreshInstall())
        let (_, first) = try phone(vault, store: try PhoneStore(path: path))
        #expect(!first.settled)
        let (_, relaunched) = try phone(vault, store: try PhoneStore(path: path))
        #expect(!relaunched.settled)
        // "Start without zones" (or "No zones to restore"), kept by the caller.
        let (_, chosen) = try phone(vault, store: try PhoneStore(path: path), noZones: true)
        #expect(chosen.settled)
    }

    /// DEC-062 item 3: the edit's version is above the item's record of that zone, so a newer remote record that
    /// this phone has not merged yet never wins over a fresh local edit.
    @Test func aFreshEditWinsOverANewerRemoteRecordOfTheSameZone() async throws {
        let vault = MemoryVault()
        let a = backupZone("A"), b = backupZone("B", metresNorth: 600)
        let (store, backup) = try phone(vault)
        try await store.zoneStore.save(a)
        try await store.zoneStore.save(b)
        // Another phone edited both three times; this phone has not synced since.
        var elsewhereA = a, elsewhereB = b
        elsewhereA.name = "A elsewhere"
        elsewhereB.name = "B elsewhere"
        vault.put(ZoneSnapshot(records: [
            ZoneRecord(zone: elsewhereA, version: 3, modifiedMs: 1), ZoneRecord(zone: elsewhereB, version: 3, modifiedMs: 1)
        ]))
        try await store.zoneStore.remove(id: a.id)
        var renamed = b
        renamed.name = "B here"
        try await store.zoneStore.save(renamed)
        #expect(try await store.zoneStore.zones() == [renamed])
        #expect(vault.kept?.record(a.id)?.deleted == true && vault.kept?.record(a.id)?.version == 4)
        #expect(vault.kept?.record(b.id)?.version == 4 && vault.kept?.zones == [renamed])
        backup.sync()
        #expect(try await store.zoneStore.zones() == [renamed])
    }

    /// DEC-062 item 4: waiters and handlers go on only once the adoption has committed; a rolled-back adoption
    /// leaves the zones unsettled.
    @Test func settledIsReleasedOnlyAfterTheAdoptionCommits() async throws {
        let failNext = Mutex(true)
        let store = try PhoneStore(writer: DatabaseQueue(), clock: { Date() }, zoneFilter: ZoneFilter(), fault: { step in
            guard step == .zoneRecordsApplied, failNext.withLock({ value in defer { value = false }; return value }) else { return }
            throw CocoaError(.fileWriteUnknown)
        })
        let home = backupZone("Home")
        let vault = MemoryVault(ZoneSnapshot(records: [ZoneRecord(zone: home, version: 1, modifiedMs: 1)]))
        let backup = ZoneBackup(store: store, vault: vault)
        livingBackups.withLock { $0.append(backup) }
        let seen = PublishedZones()
        backup.onSettled { if let zones = try? store.zoneStore.snapshot().zones { seen.set(zones) } }
        backup.sync()
        #expect(!backup.settled && seen.value == nil)
        #expect(try store.zoneStore.snapshot().isEmpty)
        #expect(backup.sync().settled)
        #expect(seen.value == [home])
    }

    /// DEC-062 item 4: the Keychain is read and written outside the store's write transaction, so a Keychain
    /// stall never holds tracking writes.
    @Test func keychainCallsRunOutsideTheStoreTransaction() async throws {
        let vault = MemoryVault()
        let (store, backup) = try phone(vault)
        let free = Mutex<[Bool]>([])
        let probe: @Sendable () -> Void = {
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                try? store.writer.write { db in try db.execute(sql: "SELECT 1") }
                done.signal()
            }
            let ok = done.wait(timeout: .now() + 2) == .success
            free.withLock { $0.append(ok) }
        }
        vault.afterNextLoad(probe)
        try await store.zoneStore.save(backupZone("A"))
        vault.afterNextLoad(probe)
        backup.sync()
        #expect(free.withLock { $0 } == [true, true])
    }
}
