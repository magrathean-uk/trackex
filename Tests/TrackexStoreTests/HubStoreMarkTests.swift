import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

@Suite struct HubStoreMarkTests {
    @Test func theHeaderParsesOnlyAsInstanceDotCount() {
        #expect(HubStoreMark(header: "0123abcd.7") == HubStoreMark(instance: "0123abcd", deletions: 7))
        for bad in [nil, "", "abc", ".4", "abc.", "abc.-1", "abc.x", "a b.1", String(repeating: "a", count: 65) + ".1"] {
            #expect(HubStoreMark(header: bad) == nil, "\(bad ?? "nil")")
        }
    }

    @Test func aMarkGoingBackwardsRequeuesOnlyConfirmedDeletesOnce() async throws {
        let clock = TestClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        let confirmed = try await store.deleteLocally(.day(day1))
        let waiting = try await store.deleteLocally(.day(day2))
        try await store.markInFlight(confirmed.id.rawValue)
        try await store.acknowledgeDelete(confirmed.id.rawValue, hubDeleted: 1)

        clock.set(clock.now.addingTimeInterval(10))
        #expect(try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 4), requestedAt: clock.now) == false)
        clock.set(clock.now.addingTimeInterval(10))
        let restored = HubStoreMark(instance: "aa", deletions: 2)
        // A request that began before the stored mark arrived may only have been answered late: not a restore.
        #expect(try await store.observeHubStore(restored, requestedAt: clock.now.addingTimeInterval(-15)) == false)
        #expect(try await store.observeHubStore(restored, requestedAt: clock.now) == true)
        #expect(try await store.observeHubStore(restored, requestedAt: clock.now.addingTimeInterval(5)) == false)

        let pending = try await store.pendingDeletes()
        #expect(pending.count == 2, "the one waiting for the hub and the one sent again")
        #expect(pending.contains { $0.id == waiting.id.rawValue })
        let tombstones = try await store.historyTombstones()
        #expect(tombstones.map(\.target) == [.day(day1), .day(day2)])
        #expect(tombstones.allSatisfy { $0.confirmedAt == nil })
    }
}
