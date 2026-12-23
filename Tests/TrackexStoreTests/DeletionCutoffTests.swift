import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// The time a day or area delete carries to a hub that takes one, so that a delete sent again from a restored phone
/// leaves what was recorded since on the hub.
@Suite struct DeletionCutoffTests {
    private let area = ZoneCircle(centre: Coordinate(latitude: north(0), longitude: baseLon), radiusMetres: 50)

    @Test func aNewDeleteCarriesTheTimeItWasAskedForOnceAStoreMarkIsHeld() async throws {
        let clock = TestClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        _ = try await store.pointSink.commit(track(from: -60, count: 2), origin: .phone, endOfStream: true)
        let day = try await store.deleteLocally(.day(day1)).id.rawValue
        let circle = try await store.deleteLocally(.area(area)).id.rawValue
        for id in [day, circle] {
            #expect(try await store.resendCutoff(of: id) == nil, "a hub that sends no mark may refuse a cutoff")
        }
        _ = try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 1), requestedAt: clock.now)
        let asked = clock.now
        clock.set(asked.addingTimeInterval(3600))
        for id in [day, circle] { #expect(try await store.resendCutoff(of: id) == asked) }

        // Repeated while it waits, the request covers what was recorded up to now.
        let repeated = try await store.deleteLocally(.day(day1))
        #expect(repeated.id.rawValue == day)
        #expect(try await store.resendCutoff(of: day) == clock.now)
    }

    /// A Watch whose clock runs ahead dates a fix after the deletion; the phone removes it, so the hub must too.
    @Test(arguments: [false, true])
    func theCutoffReachesPastEveryPointThePhoneRemoved(byArea: Bool) async throws {
        let clock = TestClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        let ahead = makePoint(90, source: .watch)
        _ = try await store.pointSink.commit([ahead], origin: watchOrigin(1), endOfStream: true)
        _ = try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 1), requestedAt: clock.now)
        let ticket = try await store.deleteLocally(byArea ? .area(area) : .day(day1))
        #expect(ticket.localDeleted == 1)
        let cutoff = try #require(try await store.resendCutoff(of: ticket.id.rawValue))
        #expect(cutoff > ahead.timestamp)
    }

    /// The first delete was refused, so the fix it removed here is still on the hub when the owner deletes again.
    @Test(arguments: [false, true])
    func aRepeatedDeleteReachesAsFarAsTheOneTheHubRefused(byArea: Bool) async throws {
        let clock = TestClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        let ahead = makePoint(90, source: .watch)
        _ = try await store.pointSink.commit([ahead], origin: watchOrigin(1), endOfStream: true)
        _ = try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 1), requestedAt: clock.now)
        let target = byArea ? DeletionTarget.area(area) : .day(day1)
        let refused = try await store.deleteLocally(target).id.rawValue
        try await store.quarantine(refused, errorCode: "refused")
        clock.set(clock.now.addingTimeInterval(30))
        let repeated = try await store.deleteLocally(target).id.rawValue
        #expect(repeated != refused)
        #expect(try #require(try await store.resendCutoff(of: repeated)) > ahead.timestamp)
    }

    @Test func aDayThatHasNotBegunAnywhereIsDeletedWhole() async throws {
        let clock = TestClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        _ = try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 1), requestedAt: clock.now)
        let ahead = try #require(LocalDay("2026-03-09"))
        let ticket = try await store.deleteLocally(.day(ahead))
        #expect(try await store.resendCutoff(of: ticket.id.rawValue) == nil)
    }
}
