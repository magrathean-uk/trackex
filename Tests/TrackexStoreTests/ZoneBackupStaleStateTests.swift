import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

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

    /// The review's case: Replace Backup has read the unreadable bytes when a readable item with a new zone and a
    /// newer tombstone for one of this phone's zones arrives, before the write. Neither is dropped.
    @Test func aReadableItemArrivingBeforeTheReplaceWriteIsMergedNotOverwritten() async throws {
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
        #expect(backup.replaceBackup().backup == .saved)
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
