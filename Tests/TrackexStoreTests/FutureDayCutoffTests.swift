import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// A day deleted before it began, once it has (#182): the request carries the deletion time, so what was recorded on
/// the day stays on the hub, and the phone alone keeps out the fixes it removed that were dated ahead.
@Suite struct FutureDayCutoffTests {
    private let ahead = LocalDay("2026-03-09")!
    /// 2026-03-08T10:00:00Z, when 9 March begins at UTC+14, in seconds after `noonDay1`.
    private let begins: TimeInterval = 7 * 86_400 - 2 * 3600
    /// Noon on 9 March, in seconds after `noonDay1`.
    private let noon: TimeInterval = 8 * 86_400

    private var removedFix: Point { makePoint(noon + 3600, source: .watch) }

    private func open(_ database: TempDatabase, _ clock: TestClock) async throws -> PhoneStore {
        let store = try database.open(clock: clock)
        _ = try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 1), requestedAt: clock.now)
        return store
    }

    private func cutoffMs(_ store: PhoneStore, _ id: Int64) async throws -> Int64? {
        try await store.resendCutoff(of: id)?.storeMilliseconds
    }

    private func confirm(_ store: PhoneStore) async throws {
        let id = try #require(try await store.pendingDeletes().first).id
        try await store.markInFlight(id)
        try await store.acknowledgeDelete(id, hubDeleted: 0)
    }

    private func restore(_ store: PhoneStore, _ instance: String, _ clock: TestClock) async throws -> Int64 {
        clock.set(clock.now.addingTimeInterval(10))
        #expect(try await store.observeHubStore(HubStoreMark(instance: instance, deletions: 1), requestedAt: clock.now))
        let pending = try await store.pendingDeletes()
        #expect(pending.count == 1)
        return try #require(pending.first).id
    }

    /// The genuine point before the removed fix's time is stored, and only the exact removed fix is refused.
    private func expectExactReplayProtection(_ store: PhoneStore) async throws {
        let genuine = makePoint(noon - 3600, metresNorth: 30)
        #expect(try await store.pointSink.commit([genuine], origin: .phone, endOfStream: true).stored == 1)
        #expect(try await store.pointSink.commit([removedFix], origin: watchOrigin(1, install: UUID()), endOfStream: true).stored == 0)
        let otherSource = makePoint(noon + 3600, metresNorth: 60)
        #expect(try await store.pointSink.commit([otherSource], origin: .phone, endOfStream: true).stored == 1)
        #expect(try await store.pendingPoints().map(\.timestamp) == [genuine.timestamp, otherSource.timestamp])
    }

    /// Failing condition before: once the day had begun the cutoff was 1 ms past the removed fix, after the genuine
    /// point, so the hub would remove that too.
    @Test func aHandoffDelayedPastTheStartOfTheDayCarriesTheDeletionTime() async throws {
        let database = try TempDatabase()
        let clock = TestClock()
        let asked = clock.now
        let id: Int64
        do {
            let store = try await open(database, clock)
            _ = try await store.pointSink.commit([removedFix], origin: watchOrigin(1), endOfStream: true)
            id = try await store.deleteLocally(.day(ahead)).id.rawValue
            clock.set(asked.addingTimeInterval(begins - 0.001))
            #expect(try await cutoffMs(store, id) == nil, "not begun anywhere")
        }
        clock.set(asked.addingTimeInterval(begins))
        let store = try database.open(clock: clock)
        #expect(try await cutoffMs(store, id) == asked.storeMilliseconds)
        clock.set(asked.addingTimeInterval(noon))
        #expect(try await cutoffMs(store, id) == asked.storeMilliseconds, "a retry carries the same")
        try await expectExactReplayProtection(store)
    }

    /// Failing condition before: the request queued before the day and sent after it began, and each one queued by a
    /// later restore, carried the time 1 ms past the removed fix.
    @Test func restoresBeforeAndAfterTheDayBeginsKeepLaterHistory() async throws {
        let database = try TempDatabase()
        let clock = TestClock()
        let asked = clock.now
        do {
            let store = try await open(database, clock)
            _ = try await store.pointSink.commit([removedFix], origin: watchOrigin(1), endOfStream: true)
            _ = try await store.deleteLocally(.day(ahead))
            try await confirm(store)
            let once = try await restore(store, "bb", clock)
            #expect(try await cutoffMs(store, once) == nil)
            try await confirm(store)
            let twice = try await restore(store, "cc", clock)
            #expect(try await cutoffMs(store, twice) == nil)
        }
        clock.set(asked.addingTimeInterval(noon))
        let store = try database.open(clock: clock)
        let waiting = try #require(try await store.pendingDeletes().first).id
        #expect(try await cutoffMs(store, waiting) == asked.storeMilliseconds, "queued before, sent after")
        try await confirm(store)
        for instance in ["dd", "ee"] {
            let again = try await restore(store, instance, clock)
            #expect(try await cutoffMs(store, again) == asked.storeMilliseconds)
            try await confirm(store)
        }
        #expect(try store.rowCount("deleted_fix") == 1)
        try await expectExactReplayProtection(store)
    }

    /// Deleting the day again once it has begun is a current day deletion with its own cutoff, which restores keep.
    /// The earlier request still carries its own deletion time (failing condition before: it was stretched to the
    /// later one's).
    @Test func aLaterDeletionKeepsItsOwnCutoffAcrossRestores() async throws {
        let clock = TestClock()
        let asked = clock.now
        let store = try PhoneStore.inMemory(clock: clock.function)
        _ = try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 1), requestedAt: clock.now)
        let first = try await store.deleteLocally(.day(ahead)).id.rawValue
        clock.set(asked.addingTimeInterval(noon))
        _ = try await store.pointSink.commit([makePoint(noon - 60)], origin: .phone, endOfStream: true)
        let dated = makePoint(noon + 90, source: .watch)
        _ = try await store.pointSink.commit([dated], origin: watchOrigin(1), endOfStream: true)
        let second = try await store.deleteLocally(.day(ahead)).id.rawValue
        let reach = dated.timestamp.storeMilliseconds + 1
        #expect(try await cutoffMs(store, first) == asked.storeMilliseconds)
        #expect(try await cutoffMs(store, second) == reach)
        try await confirm(store)
        try await confirm(store)
        for instance in ["bb", "cc"] {
            let again = try await restore(store, instance, clock)
            #expect(try await cutoffMs(store, again) == reach)
            try await confirm(store)
        }
    }

    /// The v1 limit: a hub that sent no store mark takes no cutoff, so the day goes whole even after it began.
    @Test func aHubWithoutAStoreMarkGetsNoCutoffAfterTheDayBegins() async throws {
        let clock = TestClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        let id = try await store.deleteLocally(.day(ahead)).id.rawValue
        clock.set(clock.now.addingTimeInterval(noon))
        #expect(try await cutoffMs(store, id) == nil)
    }
}
