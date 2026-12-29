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

    /// A day deleted twice, the first time refused or confirmed, has two tombstones. After a restore the hub gets one
    /// request with the later cutoff, and its reply confirms both.
    @Test(arguments: [false, true])
    func aMarkGoingBackwardsSendsOneDeleteForADayDeletedTwice(firstRefused: Bool) async throws {
        let clock = TestClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        let first = try await store.deleteLocally(.day(day1)).id.rawValue
        if firstRefused {
            try await store.quarantine(first, errorCode: "history_unavailable")
        } else {
            try await store.markInFlight(first)
            try await store.acknowledgeDelete(first, hubDeleted: 1)
        }
        clock.set(clock.now.addingTimeInterval(3600))
        let cutoff = clock.now
        let second = try await store.deleteLocally(.day(day1)).id.rawValue
        try await store.markInFlight(second)
        try await store.acknowledgeDelete(second, hubDeleted: 1)
        try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 4), requestedAt: clock.now)

        clock.set(clock.now.addingTimeInterval(10))
        #expect(try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 2), requestedAt: clock.now))
        let again = try await store.pendingDeletes()
        #expect(again.count == 1)
        let id = try #require(again.first).id
        #expect(try await store.resendCutoff(of: id) == cutoff)
        #expect(try await store.historyTombstones().map(\.confirmedAt) == [nil, nil])
        try await store.markInFlight(id)
        try await store.acknowledgeDelete(id, hubDeleted: 1)
        #expect(try await store.historyTombstones().allSatisfy { $0.confirmedAt != nil })
    }

    private func confirmPendingDelete(_ store: PhoneStore) async throws {
        let id = try #require(try await store.pendingDeletes().first).id
        try await store.markInFlight(id)
        try await store.acknowledgeDelete(id, hubDeleted: 0)
    }

    private func restore(_ store: PhoneStore, _ instance: String, clock: TestClock) async throws -> Date? {
        clock.set(clock.now.addingTimeInterval(10))
        #expect(try await store.observeHubStore(HubStoreMark(instance: instance, deletions: 1), requestedAt: clock.now))
        return try await store.resendCutoff(of: try #require(try await store.pendingDeletes().first).id)
    }

    /// The first request carries no cutoff on purpose, so neither does one sent again before the day begins. From
    /// then on the deletion time keeps what was recorded on the day.
    @Test func aFutureDayStaysWholeAcrossRestoresUntilItBegins() async throws {
        let database = try TempDatabase()
        let clock = TestClock()
        let ahead = try #require(LocalDay("2026-03-09"))
        let asked = clock.now
        do {
            let store = try database.open(clock: clock)
            _ = try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 1), requestedAt: clock.now)
            _ = try await store.deleteLocally(.day(ahead))
            try await confirmPendingDelete(store)
            #expect(try await restore(store, "bb", clock: clock) == nil)
            try await confirmPendingDelete(store)
        }
        let store = try database.open(clock: clock)
        #expect(try await restore(store, "cc", clock: clock) == nil)
        try await confirmPendingDelete(store)

        clock.set(asked.addingTimeInterval(8 * 86_400))
        let later = makePoint(8 * 86_400)
        #expect(try await store.pointSink.commit([later], origin: .phone, endOfStream: true).stored == 1)
        #expect(try await restore(store, "dd", clock: clock) == asked)
        #expect(try await store.pendingPoints() == [later])
    }

    /// An earlier build left no cutoff and no mark of intent: the deletion time stands in, as before.
    @Test func aDeleteWithoutACutoffOrMarkIsSentAgainWithItsDeletionTime() async throws {
        let clock = TestClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        let asked = clock.now
        _ = try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 1), requestedAt: clock.now)
        _ = try await store.deleteLocally(.day(try #require(LocalDay("2026-03-09"))))
        try await store.writer.write { db in try db.execute(sql: "UPDATE outbox_operation SET no_cutoff = 0") }
        try await confirmPendingDelete(store)
        #expect(try await restore(store, "bb", clock: clock) == asked)
    }

    @Test func aMarkGoingBackwardsQueuesAConfirmedImportUndoAgainWithItsKeys() async throws {
        let clock = TestClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        let points = track(from: 0, count: 1_200, source: .gpx)
        _ = try await store.pointSink.importing(.gpx, title: "a.gpx")
            .commit(points, origin: .gpx(routeID: "a#0"), endOfStream: true)
        let run = try #require(try await store.importRuns().first)
        try await store.undoImport(run.id)
        let undos = try await store.operations().map(\.id)
        #expect(undos.count == 2)
        for undo in undos {
            try await store.markInFlight(undo)
            try await store.acknowledgeDelete(undo, hubDeleted: 1, hubKept: 0)
        }
        #expect(try await store.importRuns().first?.hubUndo == .done)
        try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 4), requestedAt: clock.now)
        let revision = try store.rulesRevisionNow()

        clock.set(clock.now.addingTimeInterval(10))
        #expect(try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 2), requestedAt: clock.now))
        #expect(try store.rulesRevisionNow() > revision)
        #expect(try await store.importRuns().first?.hubUndo == .pending)
        let hidden = try await store.historyUndoneKeys(on: day1)
        #expect(!hidden.isEmpty)
        #expect(hidden.allSatisfy { $0.confirmedAt == nil })
        let again = try await store.operations()
        #expect(again.map(\.id) == undos)
        #expect(again.allSatisfy { $0.state == .queued })
        var keys: [Date] = []
        for undo in undos { keys += try #require(try await store.undoKeys(operation: undo)).timestamps }
        #expect(keys == points.map(\.timestamp))
    }
}
