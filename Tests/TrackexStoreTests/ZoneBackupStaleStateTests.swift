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
        let vault = MemoryVault()
        vault.damage(Data("not a snapshot".utf8))
        let store = try upgradedStore()
        let mine = backupZone("Mine")
        try await store.zoneStore.save(mine)
        let (_, backup) = try phone(vault, store: store)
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
        let vault = MemoryVault()
        vault.damage(Data("not a snapshot".utf8))
        let store = try upgradedStore()
        let mine = backupZone("Mine")
        let gone = backupZone("Gone", metresNorth: 300)
        try await store.zoneStore.save(mine)
        try await store.zoneStore.save(gone)
        let (_, backup) = try phone(vault, store: store)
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
