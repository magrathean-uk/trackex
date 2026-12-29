import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// #184: a union of this phone and the item beyond the zone limit is refused whole. Synthetic positions only.
@Suite struct ZoneRestoreLimitTests {
    private let shared = limitZones(ZoneLimitReached.maximum - 1)
    private let mine = limitZones(1, from: 100)[0]
    private let theirs = limitZones(1, from: 101)[0]

    private func item(_ zones: [Zone]) -> ZoneSnapshot { ZoneSnapshot(records: limitRecords(zones)) }

    /// A store holding `zones`, saved before any backup is attached; a fresh install unless `upgraded`.
    private func storeHolding(_ zones: [Zone], upgraded: Bool = false) async throws -> PhoneStore {
        let store = try upgraded ? upgradedStore() : PhoneStore.inMemory()
        for zone in zones { try await store.zoneStore.save(zone) }
        return store
    }

    @Test func mergingTwoFullListsChangesNeitherAndDoesNotSettle() async throws {
        let remote = item(shared + [theirs])
        let vault = MemoryVault(remote)
        let store = try await storeHolding(shared + [mine])
        let local = try store.zoneStore.snapshot()
        let (_, backup) = try BackupOwners().phone(vault, store: store)
        defer { backup.stop() }
        backup.sync()
        #expect(backup.status.backup == .overLimit)
        #expect(backup.status.refusal == .init(excess: 1, fixableHere: true))
        #expect(!backup.settled)
        #expect(try store.isFreshInstall())
        #expect(try store.zoneStore.snapshot() == local)
        #expect(vault.kept == remote && vault.writes == 0)
    }

    @Test func removingAZoneLetsTheUnionThroughAndKeepsItsTombstone() async throws {
        let vault = MemoryVault(item(shared + [theirs]))
        let (store, backup) = try BackupOwners().phone(vault, store: try await storeHolding(shared + [mine]))
        defer { backup.stop() }
        #expect(backup.status.backup == .overLimit)
        try await store.zoneStore.remove(id: mine.id)
        #expect(backup.status.backup == .saved && backup.status.refusal == nil)
        #expect(backup.settled)
        #expect(Set(try await store.zoneStore.zones()) == Set(shared + [theirs]))
        #expect(Set(vault.kept?.zones ?? []) == Set(shared + [theirs]))
        #expect(try store.zoneStore.snapshot().record(mine.id)?.deleted == true)
        #expect(vault.kept?.record(mine.id)?.deleted == true)
    }

    /// The edit is within the limit here, so it commits; the item's list is not overwritten.
    @Test func aSaveWhoseUnionWithTheItemIsTooLargeStaysLocal() async throws {
        let vault = MemoryVault()
        let (store, backup) = try BackupOwners().phone(vault, store: try await storeHolding(shared, upgraded: true))
        defer { backup.stop() }
        let remote = item(shared + [theirs])
        vault.put(remote)
        let writes = vault.writes
        try await store.zoneStore.save(mine)
        #expect(backup.status.backup == .overLimit && backup.settled)
        #expect(backup.status.refusal == .init(excess: 1, fixableHere: true))
        #expect(Set(try await store.zoneStore.zones()) == Set(shared + [mine]))
        #expect(vault.kept == remote && vault.writes == writes)
        backup.sync()
        #expect(Set(try await store.zoneStore.zones()) == Set(shared + [mine]))
        #expect(vault.kept == remote && vault.writes == writes)
    }

    @Test func anItemOverTheLimitOnItsOwnIsKeptAndNotAdopted() throws {
        let remote = item(shared + [mine, theirs])
        let vault = MemoryVault(remote)
        let (store, backup) = try BackupOwners().phone(vault)
        defer { backup.stop() }
        #expect(backup.status.backup == .overLimit && !backup.settled)
        #expect(try store.zoneStore.snapshot().isEmpty)
        #expect(vault.kept == remote && vault.writes == 0)
    }

    /// Nothing here can be deleted to make room. A deletion made on another phone arrives in the item, and the
    /// next sync (foreground or timer) takes it.
    @Test func anItemOverTheLimitOnItsOwnCannotBeFixedHereAndIsTakenOnceReducedElsewhere() async throws {
        let all = shared + [mine, theirs]
        let vault = MemoryVault(item(all))
        let (store, backup) = try BackupOwners().phone(vault)
        defer { backup.stop() }
        #expect(backup.status.refusal == .init(excess: 1, fixableHere: false))
        vault.put(ZoneSnapshot(records: limitRecords(shared + [mine])
            + [.tombstone(id: theirs.id, version: 2, modifiedMs: 2)]))
        backup.sync()
        #expect(backup.status.backup == .saved && backup.status.refusal == nil)
        #expect(backup.settled)
        #expect(Set(try await store.zoneStore.zones()) == Set(shared + [mine]))
    }

    /// A list stored before the limit was enforced, the same on both sides: nothing to refuse, nothing lost.
    @Test func anAlreadyOversizedListThatMatchesTheItemStaysSavedAndCanBeReduced() async throws {
        let store = try upgradedStore()
        let all = shared + [mine, theirs]
        try await store.writer.write { db in
            for record in limitRecords(all) { try GRDBZoneStore.upsert(record, db) }
        }
        let vault = MemoryVault(item(all))
        let (_, backup) = try BackupOwners().phone(vault, store: store)
        defer { backup.stop() }
        #expect(backup.status.backup == .saved && vault.writes == 0)
        try await store.zoneStore.remove(id: theirs.id)
        #expect(try await store.zoneStore.zones().count == ZoneLimitReached.maximum)
        #expect(backup.status.backup == .saved)
        #expect(vault.kept?.record(theirs.id)?.deleted == true)
    }

    /// The warning stays until a merge has been applied: a failed read does not end it.
    @Test func aRefusalOutlastsAFailedReadAndEveryChangeIsPosted() async throws {
        let vault = MemoryVault(item(shared + [theirs]))
        let (_, backup) = try BackupOwners().phone(vault, store: try await storeHolding(shared + [mine], upgraded: true))
        defer { backup.stop() }
        let posts = PostCount(backup)
        let refusal = ZoneBackup.Refusal(excess: 1, fixableHere: true)
        #expect(backup.status.refusal == refusal)

        vault.damage(Data([0]))
        backup.sync()
        #expect(backup.status.backup == .unreadable)
        #expect(backup.status.refusal == refusal)
        #expect(posts.value == 0)

        vault.put(item(shared + [mine]))
        backup.sync()
        #expect(backup.status.backup == .saved && backup.status.refusal == nil)
        #expect(posts.value == 1)

        vault.put(item(shared + [theirs, limitZones(1, from: 102)[0]]))
        backup.sync()
        #expect(backup.status.refusal != nil)
        #expect(posts.value == 2)
        backup.sync()
        #expect(posts.value == 2)
    }

    /// Zones kept but applied nowhere do not count towards the limit.
    @Test func anInactiveZoneDoesNotCountTowardsTheLimit() async throws {
        let polar = Zone(id: UUID(), name: "Pole", circle: ZoneCircle(
            centre: Coordinate(latitude: 85, longitude: 0), radiusMetres: 5000))
        let (store, backup) = try BackupOwners().phone(MemoryVault(item(shared + [mine, polar])))
        defer { backup.stop() }
        #expect(backup.settled && backup.status.backup == .saved)
        #expect(try await store.zoneStore.zones().count == ZoneLimitReached.maximum)
        #expect(backup.status.zoneCount == ZoneLimitReached.maximum + 1)
    }
}

/// Counts the refusal changes one backup posts.
private final class PostCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var observer: (any NSObjectProtocol)?

    var value: Int { lock.withLock { count } }

    init(_ backup: ZoneBackup) {
        observer = NotificationCenter.default.addObserver(
            forName: ZoneBackup.refusalDidChange, object: backup, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            lock.withLock { count += 1 }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
}
