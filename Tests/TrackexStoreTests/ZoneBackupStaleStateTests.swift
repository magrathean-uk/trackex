import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// #31 and #32: a late sync and a failed local adoption preserve records from the item.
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

    @Test func aSyncAfterRecoveryMergesTheReadableItem() async throws {
        let owners = BackupOwners()
        let vault = MemoryVault()
        vault.damage(Data("not a snapshot".utf8))
        let store = try upgradedStore()
        let mine = backupZone("Mine")
        try await store.zoneStore.save(mine)
        let (_, backup) = try owners.phone(vault, store: store)
        #expect(backup.status.backup == .unreadable)
        // The next foreground check sees another phone's now-readable copy.
        let theirs = backupZone("Theirs", metresNorth: 600)
        vault.put(ZoneSnapshot(records: [ZoneRecord(zone: theirs, version: 1, modifiedMs: 1)]))
        #expect(backup.sync().backup == .saved)
        #expect(Set(vault.kept?.zones ?? []) == [mine, theirs])
        #expect(Set(try await store.zoneStore.zones()) == [mine, theirs])
    }

    /// The vault's load and save are separate operations, like the production Keychain wrapper.
    @Test func aReadableItemArrivingDuringAnUnreadableReadSurvivesUntilTheNextSync() async throws {
        let owners = BackupOwners()
        let vault = MemoryVault()
        vault.damage(Data("not a snapshot".utf8))
        let store = try upgradedStore()
        let mine = backupZone("Mine")
        let gone = backupZone("Gone", metresNorth: 300)
        try await store.zoneStore.save(mine)
        try await store.zoneStore.save(gone)
        let (_, backup) = try owners.phone(vault, store: store)
        #expect(backup.status.backup == .unreadable)
        let theirs = backupZone("Theirs", metresNorth: 600)
        let arriving = ZoneSnapshot(records: [
            ZoneRecord(zone: theirs, version: 1, modifiedMs: 1),
            .tombstone(id: gone.id, version: 5, modifiedMs: 2)
        ])
        vault.afterNextLoad { vault.put(arriving) }
        #expect(backup.sync().backup == .unreadable)
        #expect(vault.kept == arriving)
        #expect(vault.writes == 0)
        #expect(backup.sync().backup == .saved)
        #expect(Set(vault.kept?.zones ?? []) == [mine, theirs])
        #expect(vault.kept?.record(gone.id)?.deleted == true)
        #expect(Set(try await store.zoneStore.zones()) == [mine, theirs])
    }

    @Test func aFailedAdoptionDuringAnEditIsRetriedAfterTheEditCommits() async throws {
        let owners = BackupOwners()
        let armed = Mutex(false)
        let store = try faultingStore { armed.withLock { value in defer { value = false }; return value } }
        let vault = MemoryVault()
        let (_, backup) = try owners.phone(vault, store: store)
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

/// The backups one test owns. The store's edit hook holds its backup weakly (the app keeps it for the process), so
/// an owner keeps it through the test's edits and releases it before the test reopens a store.
final class BackupOwners {
    private var backups: [ZoneBackup] = []

    /// A phone: its own store and backup over the shared vault, the hook attached, launched once.
    func phone(_ vault: MemoryVault, store: PhoneStore? = nil, noZones: Bool = false) throws -> (PhoneStore, ZoneBackup) {
        let store = try store ?? PhoneStore.inMemory()
        let backup = ZoneBackup(store: store, vault: vault, noZonesConfirmed: { noZones })
        backup.attach()
        backup.sync()
        backups.append(backup)
        return (store, backup)
    }

    /// Retires every owned backup and requires that each is then deallocated. The caller holds none of them.
    func release(sourceLocation: SourceLocation = #_sourceLocation) {
        final class Retired {
            weak var backup: ZoneBackup?
            init(_ backup: ZoneBackup) { self.backup = backup }
        }
        // `stop` also waits for the serial queue, so no edit still holds its backup.
        backups.forEach { $0.stop() }
        let retired = backups.map(Retired.init)
        backups = []
        let allGone = retired.allSatisfy { $0.backup == nil }
        #expect(allGone, "a released backup is still alive", sourceLocation: sourceLocation)
    }
}

/// #168: a backup lives as long as its owner and no longer.
@Suite struct ZoneBackupOwnershipTests {
    /// #168: edits reach the item while the test owns the backup; once released, nothing else keeps it or its store.
    @Test func aBackupTakesEditsWhileOwnedAndIsDeallocatedAfterwards() async throws {
        let vault = MemoryVault()
        weak var releasedBackup: ZoneBackup?
        weak var releasedStore: PhoneStore?
        do {
            let owners = BackupOwners()
            let store = try PhoneStore.inMemory()
            releasedStore = store
            releasedBackup = try owners.phone(vault, store: store).1
            try await store.zoneStore.save(backupZone("A"))
            #expect(vault.writes == 1 && vault.kept?.zones.map(\.name) == ["A"])
            let alive = releasedBackup != nil
            #expect(alive)
            owners.release()
            try await store.zoneStore.save(backupZone("B", metresNorth: 500))
            #expect(try await store.zoneStore.zones().count == 2)
            #expect(vault.writes == 1, "an edit after the release stays in the store")
        }
        let backupGone = releasedBackup == nil, storeGone = releasedStore == nil
        #expect(backupGone, "nothing keeps the released backup")
        #expect(storeGone, "nothing keeps its database owner")
    }

    /// Without `stop`, dropping the owner is enough: the edit hook does not keep the backup alive.
    @Test func theEditHookDoesNotKeepADroppedBackupAlive() async throws {
        let vault = MemoryVault()
        let store = try PhoneStore.inMemory()
        weak var dropped: ZoneBackup?
        do {
            let backup = ZoneBackup(store: store, vault: vault)
            backup.attach()
            dropped = backup
        }
        let gone = dropped == nil
        #expect(gone)
        try await store.zoneStore.save(backupZone("A"))
        #expect(try await store.zoneStore.zones().count == 1)
        #expect(vault.writes == 0)
    }
}
