import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// A vault in memory, with a switch that makes writes fail.
final class MemoryVault: ZoneSnapshotVault, @unchecked Sendable {
    private struct State {
        var snapshot: ZoneSnapshot?
        var failWrites = false
        var writes = 0
    }

    private let state = Mutex(State())

    init(_ snapshot: ZoneSnapshot? = nil) { state.withLock { $0.snapshot = snapshot } }

    var kept: ZoneSnapshot? { state.withLock { $0.snapshot } }
    var writes: Int { state.withLock { $0.writes } }
    func failWrites(_ value: Bool) { state.withLock { $0.failWrites = value } }

    func load() throws -> ZoneSnapshot? { state.withLock { $0.snapshot } }

    func save(_ snapshot: ZoneSnapshot) throws {
        try state.withLock {
            if $0.failWrites { throw CocoaError(.fileWriteUnknown) }
            $0.snapshot = snapshot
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

private func zone(_ name: String, metresNorth: Double = 0) -> Zone {
    Zone(id: UUID(), name: name, circle: ZoneCircle(
        centre: Coordinate(latitude: north(metresNorth), longitude: baseLon), radiusMetres: 100))
}

/// Zone revision, snapshot and replace in the phone store (DEC-055).
@Suite struct ZoneRevisionTests {
    @Test func saveAndRemoveRaiseTheRevisionWithTheChange() async throws {
        let store = try PhoneStore.inMemory()
        let zones = store.zoneStore
        #expect(try zones.revision() == 0)
        let a = zone("A")
        try await zones.save(a)
        #expect(try zones.snapshot() == ZoneSnapshot(revision: 1, zones: [a]))
        var moved = a
        moved.circle.radiusMetres = 120
        try await zones.save(moved)
        #expect(try zones.revision() == 2)
        try await zones.remove(id: a.id)
        #expect(try zones.snapshot() == ZoneSnapshot(revision: 3, zones: []))
    }

    @Test func aFailedSaveLeavesTheRevision() async throws {
        let store = try PhoneStore.inMemory()
        var bad = zone("A")
        bad.circle.radiusMetres = 1
        await #expect(throws: (any Error).self) { try await store.zoneStore.save(bad) }
        #expect(try store.zoneStore.revision() == 0)
    }

    @Test func replaceWritesZonesAndRevisionTogetherAndFiresUpdates() async throws {
        let store = try PhoneStore.inMemory()
        let zones = store.zoneStore
        try await zones.save(zone("Old"))
        var updates = zones.updates().makeAsyncIterator()
        _ = await updates.next()
        let restored = ZoneSnapshot(revision: 9, zones: [zone("A"), zone("B", metresNorth: 500)])
        try zones.replace(with: restored)
        #expect(try zones.snapshot().revision == 9)
        #expect(Set(try zones.snapshot().zones) == Set(restored.zones))
        let emitted = await updates.next()
        #expect(Set(emitted ?? []) == Set(restored.zones))
    }

    @Test func replaceRefusesAnInvalidRadiusAndChangesNothing() async throws {
        let store = try PhoneStore.inMemory()
        let a = zone("A")
        try await store.zoneStore.save(a)
        var bad = zone("B")
        bad.circle.radiusMetres = 1
        #expect(throws: (any Error).self) { try store.zoneStore.replace(with: ZoneSnapshot(revision: 5, zones: [bad])) }
        #expect(try store.zoneStore.snapshot() == ZoneSnapshot(revision: 1, zones: [a]))
    }

    @Test func migrationSeedsTheRevisionFromExistingZones() throws {
        for withZone in [false, true] {
            let queue = try DatabaseQueue()
            // Every migration up to the one before zone_meta, then a zone (or none), then the rest.
            try Schema.migrator.migrate(queue, upTo: "0015-import-undo")
            if withZone {
                try queue.write { db in
                    try db.execute(sql: "INSERT INTO zone (id, name, lat, lon, radius_m) VALUES (?, 'Z', ?, ?, 100)",
                                   arguments: [UUID().uuidString, baseLat, baseLon])
                }
            }
            try Schema.migrator.migrate(queue)
            let revision = try queue.read { db in try Int.fetchOne(db, sql: "SELECT revision FROM zone_meta WHERE id = 1") }
            #expect(revision == (withZone ? 1 : 0))
        }
    }
}

/// The launch restore and write-on-update (`ZoneBackup`).
@Suite struct ZoneBackupTests {
    @Test func launchAdoptsANewerRemote() async throws {
        let store = try PhoneStore.inMemory()
        let remote = ZoneSnapshot(revision: 4, zones: [zone("Home")])
        let vault = MemoryVault(remote)
        let backup = ZoneBackup(store: store.zoneStore, vault: vault)
        #expect(backup.restoreAtLaunch() == .adoptRemote)
        #expect(try store.zoneStore.snapshot() == remote)
        #expect(vault.writes == 0 && backup.status == .saved(revision: 4))
    }

    @Test func launchWritesANewerLocal() async throws {
        let store = try PhoneStore.inMemory()
        try await store.zoneStore.save(zone("A"))
        try await store.zoneStore.save(zone("B", metresNorth: 400))
        let vault = MemoryVault(ZoneSnapshot(revision: 1, zones: [zone("Stale")]))
        let backup = ZoneBackup(store: store.zoneStore, vault: vault)
        #expect(backup.restoreAtLaunch() == .writeLocal)
        #expect(vault.kept == (try store.zoneStore.snapshot()))
        #expect(backup.status == .saved(revision: 2))
    }

    @Test func launchDoesNothingOnEqualRevisions() async throws {
        let store = try PhoneStore.inMemory()
        let a = zone("A")
        try await store.zoneStore.save(a)
        let vault = MemoryVault(ZoneSnapshot(revision: 1, zones: [a]))
        let backup = ZoneBackup(store: store.zoneStore, vault: vault)
        #expect(backup.restoreAtLaunch() == .none)
        #expect(vault.writes == 0 && backup.status == .saved(revision: 1))
    }

    @Test func aFreshInstallWithNoSnapshotWritesNothing() throws {
        let store = try PhoneStore.inMemory()
        let vault = MemoryVault()
        let backup = ZoneBackup(store: store.zoneStore, vault: vault)
        #expect(backup.restoreAtLaunch() == .none)
        #expect(vault.kept == nil && backup.status == .empty && backup.restoreFinished)
    }

    @Test func aDeletedZoneDoesNotComeBackFromAnOlderSnapshot() async throws {
        let store = try PhoneStore.inMemory()
        let kept = zone("Kept"), gone = zone("Gone", metresNorth: 600)
        try await store.zoneStore.save(kept)
        try await store.zoneStore.save(gone)
        let vault = MemoryVault()
        let backup = ZoneBackup(store: store.zoneStore, vault: vault)
        backup.restoreAtLaunch()
        let older = try #require(vault.kept)
        try await store.zoneStore.remove(id: gone.id)
        // The removal's write failed, so the kept snapshot still lists the deleted zone at an older revision.
        let relaunched = ZoneBackup(store: store.zoneStore, vault: MemoryVault(older))
        #expect(relaunched.restoreAtLaunch() == .writeLocal)
        #expect(try await store.zoneStore.zones() == [kept])
    }

    @Test func everyChangeIsWrittenAndAFailedWriteIsRetriedAtTheNextChange() async throws {
        let store = try PhoneStore.inMemory()
        let vault = MemoryVault()
        let backup = ZoneBackup(store: store.zoneStore, vault: vault)
        backup.restoreAtLaunch()
        vault.failWrites(true)
        try await store.zoneStore.save(zone("A"))
        backup.saveIfNewer()
        #expect(vault.kept == nil)
        #expect(backup.status == .failed(revision: 1, reason: "the backup could not be saved"))
        vault.failWrites(false)
        try await store.zoneStore.save(zone("B", metresNorth: 300))
        backup.saveIfNewer()
        #expect(vault.kept?.revision == 2 && vault.kept?.zones.count == 2)
        #expect(backup.status == .saved(revision: 2))
    }

    @Test func followWritesOnZoneEdits() async throws {
        let store = try PhoneStore.inMemory()
        let vault = MemoryVault()
        let backup = ZoneBackup(store: store.zoneStore, vault: vault)
        backup.restoreAtLaunch()
        backup.follow()
        try await store.zoneStore.save(zone("A"))
        for _ in 0..<200 where vault.kept?.revision != 1 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(vault.kept?.revision == 1)
    }

    @Test func restoredWaitsForTheLaunchRestore() async throws {
        let store = try PhoneStore.inMemory()
        let backup = ZoneBackup(store: store.zoneStore, vault: MemoryVault(ZoneSnapshot(revision: 2, zones: [zone("A")])))
        let published = PublishedZones()
        // What the watch context does: wait for the restore, then read the zones it hands on.
        let publisher = Task {
            await backup.restored()
            published.set(try await store.zoneStore.zones())
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(published.value == nil)
        backup.restoreAtLaunch()
        try await publisher.value
        #expect(published.value?.count == 1)
    }
}
