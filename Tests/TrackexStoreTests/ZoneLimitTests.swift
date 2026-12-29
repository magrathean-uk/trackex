import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// #184: the zone limit is decided where the zone is written. Synthetic positions only.
@Suite struct ZoneStoreLimitTests {
    /// Both saves are asked for while 99 zones are kept, and neither writes before both have been asked for.
    @Test func twoRacingSavesAtOneBelowTheLimitKeepExactlyTheLimit() async throws {
        let store = try PhoneStore.inMemory()
        for zone in limitZones(ZoneLimitReached.maximum - 1) { try await store.zoneStore.save(zone) }
        let meeting = Meeting()
        store.zoneEditHook.install { _ in
            await meeting.arrive()
            return false
        }
        let extras = limitZones(2, from: ZoneLimitReached.maximum)
        let first = Task { try await store.zoneStore.save(extras[0]) }
        let second = Task { try await store.zoneStore.save(extras[1]) }
        let results = [await first.result, await second.result]
        #expect(results.compactMap(refusal).count == 1)
        #expect(try await store.zoneStore.zones().count == ZoneLimitReached.maximum)
    }

    /// The same through the backup: the first save stalls in the Keychain while the second is asked for.
    @Test func twoRacingSavesThroughTheBackupKeepExactlyTheLimitHereAndInTheItem() async throws {
        let vault = MemoryVault()
        let (store, backup) = try BackupOwners().phone(vault, store: try upgradedStore())
        defer { backup.stop() }
        for zone in limitZones(ZoneLimitReached.maximum - 1) { try await store.zoneStore.save(zone) }
        let entered = Mutex(false), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        vault.afterNextLoad {
            entered.withLock { $0 = true }
            release.wait()
        }
        let extras = limitZones(2, from: ZoneLimitReached.maximum)
        let slow = Task { try await store.zoneStore.save(extras[0]) }
        let deadline = ContinuousClock.now + .seconds(60)
        while !entered.withLock({ $0 }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(entered.withLock { $0 })
        let quick = Task { try await store.zoneStore.save(extras[1]) }
        try await Task.sleep(for: .milliseconds(100))
        release.signal()
        try await slow.value
        let second = await quick.result
        #expect(refusal(second) != nil)
        #expect(try await store.zoneStore.zones().count == ZoneLimitReached.maximum)
        #expect(vault.kept?.activeZoneCount == ZoneLimitReached.maximum)
        #expect(vault.kept?.record(extras[1].id) == nil)
    }

    @Test func applyingASnapshotThatWouldPassTheLimitChangesNothing() async throws {
        let store = try PhoneStore.inMemory()
        let zones = limitZones(ZoneLimitReached.maximum + 1)
        for zone in zones.dropLast() { try await store.zoneStore.save(zone) }
        let before = try store.zoneStore.snapshot()
        // A deletion beside two additions: none of it is taken.
        let incoming = ZoneSnapshot(records: limitRecords([zones[ZoneLimitReached.maximum]] + limitZones(1, from: 200))
            + [.tombstone(id: zones[0].id, version: 5, modifiedMs: 5)])
        #expect(throws: ZoneLimitReached.self) { try store.zoneStore.apply(incoming) }
        #expect(try store.zoneStore.snapshot() == before)
    }
}

/// Releases two callers together, once both have arrived.
private actor Meeting {
    private var first: CheckedContinuation<Void, Never>?

    func arrive() async {
        if let first {
            self.first = nil
            first.resume()
        } else {
            await withCheckedContinuation { first = $0 }
        }
    }
}

private func refusal(_ result: Result<Void, any Error>) -> ZoneLimitReached? {
    guard case let .failure(error) = result else { return nil }
    return error as? ZoneLimitReached
}

/// Distinct synthetic zones around the base point.
func limitZones(_ count: Int, from start: Int = 0) -> [Zone] {
    (start..<start + count).map { backupZone("Z\($0)", metresNorth: Double($0) * 300) }
}

func limitRecords(_ zones: [Zone]) -> [ZoneRecord] {
    zones.map { ZoneRecord(zone: $0, version: 1, modifiedMs: 1) }
}
