import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// Deleted fixes that were never in `point`: held above a gap, held back by the zone filter, or sent again (#182).
@Suite struct DeletedHeldPointTests {
    private let area = ZoneCircle(centre: Coordinate(latitude: north(0), longitude: baseLon), radiusMetres: 50)
    private let renewed = UUID(uuidString: "2C3D4E5F-6A7B-4C8D-9E0F-1A2B3C4D5E6F")!

    private func target(byArea: Bool) -> DeletionTarget { byArea ? .area(area) : .day(day1) }

    /// The times every held batch and filter state still keeps a position for. A zone anchor has no accuracy and is
    /// a circle's centre, not a position of the fix.
    private func keptTimes(_ store: PhoneStore) async throws -> [Date] {
        try await store.writer.read { db in
            try (HeldBatchRows.points(db) + FilterStateRows.points(db))
                .filter { $0.horizontalAccuracy >= 0 }.map(\.timestamp)
        }
    }

    enum Waiting: CaseIterable, Sendable { case heldBatch, filterState }

    /// Failing condition before: the fix, dated after the deletion, left no key (and a day delete left it in place),
    /// so it was stored when released or sent again under a new install.
    @Test(arguments: [false, true], Waiting.allCases)
    func aClockAheadFixStillWaitingAtTheDeleteStaysDeleted(byArea: Bool, waiting: Waiting) async throws {
        let database = try TempDatabase()
        let fix = makePoint(90, source: .watch)
        let seq = waiting == .heldBatch ? 2 : 1
        do {
            let store = try database.open()
            _ = try await store.pointSink.commit([fix], origin: watchOrigin(seq), endOfStream: false)
            #expect(try await keptTimes(store) == [fix.timestamp] || waiting == .filterState)
            #expect(try store.rowCount("point") == 0)
            _ = try await store.deleteLocally(target(byArea: byArea))
            #expect(try await !keptTimes(store).contains(fix.timestamp))
            #expect(try store.rowCount("deleted_fix") == 1)
        }
        let store = try database.open()
        let replay = try await store.pointSink.commit([fix], origin: watchOrigin(1, install: renewed), endOfStream: true)
        #expect(replay.stored == 0 && replay.droppedByTombstone == 1 && replay.ackedSeq == 1)
        let later = makePoint(120, metresNorth: 200, source: .watch)
        #expect(try await store.pointSink.commit([later], origin: watchOrigin(2, install: renewed), endOfStream: true).stored == 1)
        #expect(try await store.pendingPoints().map(\.timestamp) == [later.timestamp])
    }

    @Test(arguments: [StoreStep.matchingPointsDeleted, .tombstoneWritten])
    func aDeleteCutOffKeepsTheWaitingFixAndNoKey(step: StoreStep) async throws {
        let database = try TempDatabase()
        let fix = makePoint(90, source: .watch)
        let probe = FaultProbe(step)
        do {
            let store = try database.open(fault: probe.hook)
            _ = try await store.pointSink.commit([fix], origin: watchOrigin(2), endOfStream: false)
            await #expect(throws: InjectedAbort.self) { try await store.deleteLocally(.day(day1)) }
            #expect(probe.didFire)
        }
        let store = try database.open()
        #expect(try store.rowCount("deleted_fix") == 0)
        #expect(try await keptTimes(store) == [fix.timestamp])
    }

    /// Failing condition before: a refused replay was written to the held rows or the filter state.
    @Test(arguments: [false, true], Waiting.allCases)
    func aRefusedReplayIsNotPersisted(byArea: Bool, waiting: Waiting) async throws {
        let store = try PhoneStore.inMemory(clock: TestClock().function)
        let ahead = makePoint(90, source: .watch)
        _ = try await store.pointSink.commit([ahead], origin: watchOrigin(1), endOfStream: true)
        _ = try await store.deleteLocally(target(byArea: byArea))
        // One key kept by the delete, one covered by the tombstone alone.
        let replayed = [makePoint(-60, source: .watch), ahead]
        let seq = waiting == .heldBatch ? 2 : 1
        _ = try await store.pointSink.commit(replayed, origin: watchOrigin(seq, install: renewed), endOfStream: false)
        #expect(try await keptTimes(store).isEmpty)
        #expect(try store.rowCount("point") == 0)
    }

    /// Failing condition before: the direct path compared the exact cutoff and accepted the fix, while the held
    /// path compared the cutoff rounded up to a millisecond and refused it.
    @Test func aFixWithinTheCutoffsMillisecondIsUnpositionedDirectAndHeld() async throws {
        let position = HubRecoveryPosition(identity: "test-hub", generation: 1, revision: 5)
        let acceptance = HubInputAcceptance(
            position: position, recordedAtOrAfter: Date(timeIntervalSince1970: noonDay1 + 10.00025))
        let fix = makePoint(10.0003, source: .watch)
        for seq in [1, 2] {
            let store = try PhoneStore.inMemory()
            let sink = GRDBPointSink(store: store, managedInputAcceptance: { acceptance })
            _ = try await sink.commit([fix], origin: watchOrigin(seq), endOfStream: true)
            if seq == 2 { _ = try await sink.commit([], origin: watchOrigin(1), endOfStream: true) }
            #expect(try store.rowCount("point") == 1)
            #expect(try store.rowCount("point_input_position") == 0, "batch \(seq)")
        }
    }

    /// Failing condition before: the request was still sent without a cutoff once the day had begun, which would
    /// remove what had been recorded on it since.
    @Test(arguments: [false, true])
    func anOpenDayDeleteSentAfterTheDayBeginsKeepsWhatFollows(removedAhead: Bool) async throws {
        let database = try TempDatabase()
        let clock = TestClock()
        let asked = clock.now
        let ahead = try #require(LocalDay("2026-03-09"))
        let wrong = makePoint(8 * 86_400)
        do {
            let store = try database.open(clock: clock)
            _ = try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 1), requestedAt: clock.now)
            if removedAhead { _ = try await store.pointSink.commit([wrong], origin: .phone, endOfStream: true) }
            let first = try await store.deleteLocally(.day(ahead)).id.rawValue
            #expect(try await store.resendCutoff(of: first) == nil)
            try await store.markInFlight(first)
            try await store.acknowledgeDelete(first, hubDeleted: 0)
            clock.set(clock.now.addingTimeInterval(10))
            #expect(try await store.observeHubStore(HubStoreMark(instance: "bb", deletions: 1), requestedAt: clock.now))
        }
        let store = try database.open(clock: clock)
        let again = try #require(try await store.pendingDeletes().first).id
        #expect(try await store.resendCutoff(of: again) == nil, "the day has not begun")
        clock.set(asked.addingTimeInterval(8 * 86_400))
        let cutoff = try #require(try await store.resendCutoff(of: again))
        #expect(cutoff.storeMilliseconds == asked.storeMilliseconds)
    }
}

/// A fix refused on arrival because a delete covers it passes on the break it carried.
@Suite struct DeletedIncomingBreakTests {
    enum Delivery: CaseIterable, Sendable { case direct, held, reopened }

    private let area = ZoneCircle(centre: Coordinate(latitude: north(0), longitude: baseLon), radiusMetres: 50)

    /// Covered by either delete at noon: before it, and inside `area`.
    private var removed: Point {
        var point = makePoint(-60, source: .watch)
        point.breakBefore = true
        return point
    }

    private func keptTimes(_ store: PhoneStore) async throws -> [Date] {
        try await store.writer.read { db in
            try (HeldBatchRows.points(db) + FilterStateRows.points(db)).map(\.timestamp)
        }
    }

    /// Failing condition before, for a day delete: the tombstone filter dropped the fix with its break, so no point
    /// carried it, directly or through a held batch. An area delete also leaves a gap record; both mark one point.
    @Test(arguments: [false, true], Delivery.allCases)
    func theNextPointTakesTheBreakOfARemovedOne(byArea: Bool, delivery: Delivery) async throws {
        let database = try TempDatabase()
        var store = try database.open()
        _ = try await store.deleteLocally(byArea ? .area(area) : .day(day1))
        let next = makePoint(60, metresNorth: 200, source: .watch)
        let last = makePoint(70, metresNorth: 215, source: .watch)
        let batch = [removed, next, last]
        let seq = delivery == .direct ? 1 : 2
        let first = try await store.pointSink.commit(batch, origin: watchOrigin(seq), endOfStream: true)
        #expect(first.ackedSeq == (delivery == .direct ? 1 : 0))
        #expect(try await !keptTimes(store).contains(removed.timestamp))
        if delivery == .reopened {
            try store.close()
            store = try database.open()
        }
        if delivery == .direct {
            #expect(first.stored == 2 && first.droppedByTombstone == 1)
        } else {
            let closing = try await store.pointSink.commit([], origin: watchOrigin(1), endOfStream: true)
            #expect(closing.ackedSeq == 2 && closing.stored == 2)
        }
        let pending = try await store.pendingPoints()
        #expect(pending.map(\.timestamp) == [next.timestamp, last.timestamp])
        #expect(pending.map(\.breakBefore) == [true, false])
        #expect(try await !keptTimes(store).contains(removed.timestamp))

        let retry = try await store.pointSink.commit(batch, origin: watchOrigin(seq), endOfStream: true)
        #expect(retry == PointSinkReceipt(ackedSeq: seq, repeatedBatch: true))
        #expect(try await store.pendingPoints() == pending)
    }

    /// Failing condition before: a removed fix at the end of a delivery left the stream owing nothing.
    @Test(arguments: [1, 2])
    func aRemovedFixAloneLeavesTheBreakForTheNextBatch(firstSeq: Int) async throws {
        let store = try PhoneStore.inMemory(clock: TestClock().function)
        _ = try await store.deleteLocally(.day(day1))
        let next = makePoint(60, metresNorth: 200, source: .watch)
        let last = makePoint(70, metresNorth: 215, source: .watch)
        if firstSeq == 2 { _ = try await store.pointSink.commit([next, last], origin: watchOrigin(2), endOfStream: true) }
        let only = try await store.pointSink.commit([removed], origin: watchOrigin(1), endOfStream: true)
        #expect(only.droppedByTombstone == 1 && only.ackedSeq == firstSeq)
        #expect(try await !keptTimes(store).contains(removed.timestamp))
        if firstSeq == 1 { _ = try await store.pointSink.commit([next, last], origin: watchOrigin(2), endOfStream: true) }
        #expect(try await store.pendingPoints().map(\.breakBefore) == [true, false])
    }

    /// Failing condition before: the break was lost although the next fix was still held by the zone filter.
    @Test func theBreakGoesToThePointStillHeldByTheFilter() async throws {
        let store = try PhoneStore.inMemory(clock: TestClock().function)
        _ = try await store.deleteLocally(.day(day1))
        let next = makePoint(60, metresNorth: 200, source: .watch)
        let last = makePoint(70, metresNorth: 215, source: .watch)
        _ = try await store.pointSink.commit([removed, next], origin: watchOrigin(1), endOfStream: false)
        #expect(try await !keptTimes(store).contains(removed.timestamp))
        _ = try await store.pointSink.commit([last], origin: watchOrigin(2), endOfStream: true)
        let pending = try await store.pendingPoints()
        #expect(pending.map(\.timestamp) == [next.timestamp, last.timestamp])
        #expect(pending.map(\.breakBefore) == [true, false])
    }

    /// Failing condition before: a break first carried by a repeated copy, on a fix since deleted, reached no point.
    @Test func aRepeatedCopyPassesOnTheBreakOfARemovedFix() async throws {
        let store = try PhoneStore.inMemory(clock: TestClock().function)
        _ = try await store.deleteLocally(.day(day1))
        var plain = removed
        plain.breakBefore = false
        let next = makePoint(60, metresNorth: 200, source: .watch)
        _ = try await store.pointSink.commit([plain, next], origin: watchOrigin(1), endOfStream: true)
        #expect(try await store.pendingPoints().map(\.breakBefore) == [false])
        for _ in 0..<2 {
            let repeated = try await store.pointSink.commit([removed, next], origin: watchOrigin(1), endOfStream: true)
            #expect(repeated.repeatedBatch && repeated.ackedSeq == 1 && repeated.stored == 0)
            #expect(try await store.pendingPoints().map(\.breakBefore) == [true])
        }
    }
}
