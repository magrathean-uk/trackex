import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

@Suite struct HistoryReadsTests {
    @Test func historyTombstonesCarryTheHubConfirmationTime() async throws {
        let clock = TestClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        let circle = ZoneCircle(centre: Coordinate(latitude: baseLat, longitude: baseLon), radiusMetres: 100)
        let dayTicket = try await store.deleteLocally(.day(day1))
        let deletedAt = clock.now
        let areaTicket = try await store.deleteLocally(.area(circle))

        var tombstones = try await store.historyTombstones()
        #expect(tombstones.map(\.target) == [.day(day1), .area(circle)])
        #expect(tombstones.allSatisfy { $0.deletedAt == deletedAt && $0.confirmedAt == nil })

        try await store.markInFlight(dayTicket.id.rawValue)
        clock.set(deletedAt.addingTimeInterval(60))
        try await store.acknowledgeDelete(dayTicket.id.rawValue, hubDeleted: 3)
        try await store.quarantine(areaTicket.id.rawValue, errorCode: "invalid_radius")
        tombstones = try await store.historyTombstones()
        #expect(tombstones[0].confirmedAt == clock.now)
        #expect(tombstones[1].confirmedAt == nil, "a quarantined delete is never confirmed")

        #expect(tombstones[0].applies(toReplyRequestedAt: deletedAt.addingTimeInterval(30)))
        #expect(tombstones[0].applies(toReplyRequestedAt: clock.now), "a request sent at the confirmation instant may predate it")
        #expect(!tombstones[0].applies(toReplyRequestedAt: clock.now.addingTimeInterval(1)))
        #expect(tombstones[1].applies(toReplyRequestedAt: clock.now.addingTimeInterval(3600)))
    }

    @Test func historyTombstonesCoverLikeThePointSink() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + 60))
        let store = try PhoneStore.inMemory(clock: clock.function)
        _ = try await store.deleteLocally(.day(day1))
        let tombstone = try #require(try await store.historyTombstones().first)
        #expect(tombstone.covers(makePoint(0)))
        #expect(!tombstone.covers(makePoint(120)), "a point after deleted_at is not covered")
        #expect(!tombstone.covers(makePoint(-86_400)), "another day is not covered")
    }
}
