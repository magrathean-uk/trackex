import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexHistory

/// Issue #216 (DEC-064): a hub restored from a copy older than a confirmed deletion must not bring the deleted
/// history back. The phone notices by the hub's database mark and sends its confirmed deletions again.
@Suite struct HubRestoreTests {
    private let before = HubStoreMark(instance: "aaaa", deletions: 0)
    private let confirmed = HubStoreMark(instance: "aaaa", deletions: 1)
    private let day10 = LocalDay("2026-03-10")!

    /// The hub serving day 1, day 2 and day 10 (the state before the deletion, or a restored copy of it).
    private func serveEverything(_ rig: Rig, mark: HubStoreMark?) async {
        await rig.hub.setStoreMark(mark)
        await rig.hub.setDays([.init(nil, [summary(day1), summary(day2), summary(day10)], nil, "d-\(mark?.deletions ?? -1)")])
        for day in [day1, day2, day10] { await rig.hub.setDay(day, [.init(nil, walk(on: day), nil, "p-\(day)")]) }
        await rig.hub.setTracks(.all, level: 3, [.init(nil, [straightTrack(day1), straightTrack(day2), straightTrack(day10)], nil, "t-1")])
    }

    private func serveAfterDeletion(_ rig: Rig, mark: HubStoreMark?) async {
        await rig.hub.setStoreMark(mark)
        await rig.hub.setDays([.init(nil, [summary(day2), summary(day10)], nil, "d-after")])
        await rig.hub.setDay(day1, [.init(nil, [], nil, "p-empty")])
    }

    /// Deletes day 1 and the circle, and has the hub confirm both one minute later.
    private func deleteAndConfirm(_ rig: Rig) async throws -> [DeletionTicket] {
        rig.clock.set(noon(deletionDay))
        let tickets = [try await rig.store.deleteLocally(.day(day1)), try await rig.store.deleteLocally(.area(deletedCircle))]
        rig.clock.set(noon(deletionDay) + 60)
        for ticket in tickets {
            try await rig.store.markInFlight(ticket.id.rawValue)
            try await rig.store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 5)
        }
        return tickets
    }

    @Test func aRestoredHubKeepsDeletedHistoryHiddenAndGetsTheDeletionsAgain() async throws {
        let rig = try Rig()
        await serveEverything(rig, mark: before)
        #expect(try await rig.history.days(from: day1, to: day10).value.map(\.date) == [day1, day2, day10])

        _ = try await deleteAndConfirm(rig)
        rig.clock.set(noon(deletionDay) + 3600)
        await serveAfterDeletion(rig, mark: confirmed)
        #expect(try await rig.history.days(from: day1, to: day10).value.map(\.date) == [day2, day10])
        #expect(try await rig.store.pendingDeletes().isEmpty, "a hub that kept its deletions needs nothing sent")

        // The copy from before the deletion is put back: same database, lower count.
        rig.clock.set(noon(deletionDay) + 7200)
        await serveEverything(rig, mark: before)
        let days = try await rig.history.days(from: day1, to: day10)
        #expect(days.value.map(\.date) == [day2, day10], "the deleted day stays hidden although the hub confirmed earlier")
        #expect(try await rig.history.day(day1).value.points.isEmpty)
        let areaDay = try await rig.history.day(day2).value.points
        #expect(clear(of: deletedCircle, areaDay.map(\.coordinate)), "the deleted area stays clear on day detail")
        let tracks = try await rig.history.tracks(period: .all, level: 3)
        #expect(tracks.value.days.map(\.date) == [day2, day10])
        #expect(tracks.value.days[0].lines.allSatisfy { clear(of: deletedCircle, $0.coordinates) })
        #expect(tracks.value.days[1] == straightTrack(day10), "a day recorded after the deletion is not clipped")

        // Both deletions are queued again; the hub confirms them under the same, restored mark.
        let queued = try await rig.store.pendingDeletes()
        #expect(queued.count == 2)
        #expect(Set(queued.map(\.id)).count == 2)
        let tombstones = try await rig.store.historyTombstones()
        #expect(tombstones.allSatisfy { $0.confirmedAt == nil }, "they apply until the hub confirms again")

        rig.clock.set(noon(deletionDay) + 7260)
        for operation in queued {
            try await rig.store.markInFlight(operation.id)
            try await rig.store.acknowledgeDelete(operation.id, hubDeleted: 5)
        }
        let reconfirmed = try await rig.store.historyTombstones()
        #expect(reconfirmed.allSatisfy { $0.confirmedAt == rig.clock.now })
        rig.clock.set(noon(deletionDay) + 7500)
        await serveAfterDeletion(rig, mark: HubStoreMark(instance: "aaaa", deletions: 1))
        #expect(try await rig.history.days(from: day1, to: day10).value.map(\.date) == [day2, day10])
        #expect(try await rig.store.pendingDeletes().isEmpty, "the mark is back at the confirmed count: nothing more to send")
    }

    /// F-222: day 1 is deleted and recorded on again; the hub is restored and the re-sent deletion removes nothing
    /// there, so the body and its tag never change. The day hidden meanwhile comes back all the same.
    @Test func aDayHiddenAfterARestoreComesBackAlthoughTheHubsTagIsUnchanged() async throws {
        let rig = try Rig()
        await rig.hub.setStoreMark(before)
        await rig.hub.setDays([.init(nil, [summary(day1), summary(day2)], nil, "d-same")])
        await rig.hub.setTracks(.all, level: 3, [.init(nil, [straightTrack(day1), straightTrack(day2)], nil, "t-same")])
        func shown() async throws -> [[LocalDay]] {
            [try await rig.history.days(from: day1, to: day10).value.map(\.date),
             try await rig.history.tracks(period: .all, level: 3).value.days.map(\.date)]
        }
        _ = try await shown()
        rig.clock.set(noon(deletionDay))
        let ticket = try await rig.store.deleteLocally(.day(day1))
        rig.clock.advance(60)
        try await rig.store.markInFlight(ticket.id.rawValue)
        try await rig.store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 5)
        rig.clock.advance(60)
        await rig.hub.setStoreMark(confirmed)
        #expect(try await shown() == [[day1, day2], [day1, day2]], "recorded on again after the deletion")

        rig.clock.advance(60)
        await rig.hub.setStoreMark(before)
        #expect(try await shown() == [[day2], [day2]], "hidden until the restored hub confirms again")

        rig.clock.advance(60)
        for operation in try await rig.store.pendingDeletes() {
            try await rig.store.markInFlight(operation.id)
            try await rig.store.acknowledgeDelete(operation.id, hubDeleted: 0)
        }
        rig.clock.advance(60)
        await rig.hub.setStoreMark(confirmed)
        #expect(try await shown() == [[day1, day2], [day1, day2]])
    }

    @Test func aRestoreAsksTheOutboxToFlushOnceAndAnOrdinaryReadDoesNot() async throws {
        let outbox = FlushCounter()
        let rig = try Rig(outbox: outbox)
        await serveEverything(rig, mark: before)
        _ = try await rig.history.days(from: day1, to: day10)
        _ = try await deleteAndConfirm(rig)
        rig.clock.set(noon(deletionDay) + 3600)
        await serveAfterDeletion(rig, mark: confirmed)
        _ = try await rig.history.days(from: day1, to: day10)
        try await Task.sleep(for: .milliseconds(100))
        #expect(outbox.flushes == 0, "a hub that kept its deletions needs no repair")

        rig.clock.set(noon(deletionDay) + 7200)
        await serveEverything(rig, mark: before)
        _ = try await rig.history.days(from: day1, to: day10)
        for _ in 0..<500 where outbox.flushes == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(outbox.flushes == 1)
        // Reading again before the hub confirms re-queues nothing and asks for nothing more.
        _ = try await rig.history.days(from: day1, to: day10)
        try await Task.sleep(for: .milliseconds(100))
        #expect(outbox.flushes == 1)
    }

    /// The copy ends at the backup: a read that notices it queues what the phone uploaded since, once.
    @Test func aReadThatNoticesARestoreQueuesThePointsThePhoneStillStores() async throws {
        let rig = try Rig(clock: TestClock(noon(day10) + 3600))
        await serveEverything(rig, mark: confirmed)
        _ = try await rig.store.pointSink.commit(walk(on: day10), origin: .phone, endOfStream: true)
        let batch = try #require(try await rig.store.formBatch())
        try await rig.store.markInFlight(batch.id)
        try await rig.store.acknowledgeBatch(batch.id)
        _ = try await rig.history.days(from: day1, to: day10)
        #expect(try await rig.store.pendingPoints().isEmpty, "a hub that kept its data gets nothing again")

        rig.clock.advance(60)
        await serveEverything(rig, mark: before)
        _ = try await rig.history.days(from: day1, to: day10)
        #expect(try await rig.store.pendingPoints().map(\.timestamp) == walk(on: day10).map(\.timestamp))
        #expect(try await rig.store.hubStoreMark() == before)
    }

    @Test func aNewDatabaseInstanceCountsAsARestoreToo() async throws {
        let rig = try Rig()
        await serveEverything(rig, mark: before)
        _ = try await rig.history.days(from: day1, to: day10)
        _ = try await deleteAndConfirm(rig)
        rig.clock.set(noon(deletionDay) + 3600)
        await serveEverything(rig, mark: HubStoreMark(instance: "bbbb", deletions: 5))
        let days = try await rig.history.days(from: day1, to: day10)
        #expect(days.value.map(\.date) == [day2, day10])
        #expect(try await rig.store.pendingDeletes().count == 2)
    }

    @Test func aNormalRestartOrAFurtherDeletionDoesNotSendAnythingAgain() async throws {
        let rig = try Rig()
        await serveEverything(rig, mark: before)
        _ = try await rig.history.days(from: day1, to: day10)
        _ = try await deleteAndConfirm(rig)
        rig.clock.set(noon(deletionDay) + 3600)
        await serveAfterDeletion(rig, mark: confirmed)
        for _ in 0..<2 { _ = try await rig.history.days(from: day1, to: day10) }
        // Another phone deletes: the count only rises.
        await serveAfterDeletion(rig, mark: HubStoreMark(instance: "aaaa", deletions: 9))
        _ = try await rig.history.days(from: day1, to: day10)
        #expect(try await rig.store.pendingDeletes().isEmpty)
        let tombstones = try await rig.store.historyTombstones()
        #expect(tombstones.allSatisfy { $0.confirmedAt != nil })
        #expect(try await rig.store.hubStoreMark() == HubStoreMark(instance: "aaaa", deletions: 9))
    }

    @Test func anOlderHubWithoutAMarkBehavesAsBefore() async throws {
        let rig = try Rig()
        await serveEverything(rig, mark: nil)
        _ = try await rig.history.days(from: day1, to: day10)
        _ = try await deleteAndConfirm(rig)
        rig.clock.set(noon(deletionDay) + 3600)
        // The confirmed deletion no longer applies to a later reply, and nothing is queued: today's behaviour.
        let days = try await rig.history.days(from: day1, to: day10)
        #expect(days.value.map(\.date) == [day1, day2, day10])
        #expect(try await rig.store.pendingDeletes().isEmpty)
        #expect(try await rig.store.hubStoreMark() == nil)
    }
}
