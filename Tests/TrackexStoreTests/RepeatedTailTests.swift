import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// A repeated Watch batch whose new break is on its last fix, deleted since: the flag moves on to what follows.
@Suite struct RepeatedTailTests {
    /// Two fixes on the first day, which the tests delete.
    private let deleted = track(from: 100, count: 2, source: .watch)
    /// The same batch as sent again, with the break on its last fix.
    private var repair: [Point] {
        var points = deleted
        points[1].breakBefore = true
        return points
    }
    /// Two fixes on the second day.
    private let following = track(from: 86_500, count: 2, startMetres: 300, source: .watch)
    private let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + 100_000))
    private let stream = "watch:\(watchInstall.uuidString)"

    private func repeated(acked: Int = 1, queued: Bool) -> PointSinkReceipt {
        PointSinkReceipt(ackedSeq: acked, repeatedBatch: true, queuedGapCarrier: queued)
    }

    private func commit(_ points: [Point], _ seq: Int, _ store: PhoneStore, end: Bool = true) async throws
        -> PointSinkReceipt {
        try await store.pointSink.commit(points, origin: watchOrigin(seq), endOfStream: end)
    }

    private func uploadAll(_ store: PhoneStore) async throws {
        let upload = try #require(try await store.formBatch())
        try await store.markInFlight(upload.id)
        _ = try store.withCurrentBatch(upload.id) { $0 }
        try await store.acknowledgeBatch(upload.id)
    }

    private func state(_ store: PhoneStore) async throws -> ZoneFilterState {
        try await store.writer.read { [stream] db in try FilterStateRows.load(stream, db) }
    }

    /// Old behaviour: the successor kept no break, and a sent one was not queued again.
    @Test(arguments: [false, true])
    func theFlagGoesToTheStoredSuccessorAndNoDeletedTimeIsKept(sent: Bool) async throws {
        let store = try PhoneStore.inMemory(clock: clock.function)
        _ = try await commit(deleted, 1, store)
        _ = try await commit(following, 2, store)
        if sent { try await uploadAll(store) }
        _ = try await store.deleteLocally(.day(day1))

        #expect(try await commit(repair, 1, store) == repeated(acked: 2, queued: true))
        let expected = sent ? [following[0]] : following
        var pending = try await store.pendingPoints()
        #expect(pending.map(\.timestamp) == expected.map(\.timestamp))
        #expect(pending.map(\.breakBefore) == (sent ? [true] : [true, false]))
        #expect(try await commit(repair, 1, store) == repeated(acked: 2, queued: false))

        // A restored hub gets the stored points again, and still no time of a deleted one.
        try await store.queueStoredPoints()
        pending = try await store.pendingPoints()
        #expect(pending.map(\.timestamp) == following.map(\.timestamp))
        #expect(pending.map(\.breakBefore) == [true, false])
        #expect(try store.rowCount("watch_privacy_gap") == 0)
        // The delete sends its date and the usual cutoff only.
        let sends = try await store.writer.read { [now = clock.now] db in
            try Bool.fetchOne(db, sql: """
                SELECT delete_day = ? AND delete_lat IS NULL AND delete_lon IS NULL AND delete_radius_m IS NULL
                    AND resend_before_ms = ? FROM outbox_operation WHERE kind = 'delete'
                """, arguments: [day1.description, now.storeMilliseconds])
        }
        #expect(sends == true)
    }

    /// Old behaviour: the stream owed nothing, so the first point after the restart had no break.
    @Test func withNoSuccessorTheStreamOwesTheBreakPastARestart() async throws {
        let database = try TempDatabase()
        let delete: Int64
        do {
            let store = try database.open(clock: clock)
            _ = try await commit(deleted, 1, store)
            delete = try await store.deleteLocally(.day(day1)).id.rawValue
            #expect(try await commit(repair, 1, store) == repeated(queued: false))
        }
        let store = try database.open(clock: clock)
        #expect(try await state(store) == ZoneFilterState(previousRaw: nil, previousRawInside: true), "no position")
        #expect(try await commit(repair, 1, store) == repeated(queued: false))

        _ = try await commit(following, 2, store)
        #expect(try await store.pendingPoints().map(\.breakBefore) == [true, false])
        // The copy again, after the later batch and after its upload.
        #expect(try await commit(repair, 1, store) == repeated(acked: 2, queued: false))
        // The delete goes first: it is ahead of the points in the queue.
        try await store.markInFlight(delete)
        try await store.acknowledgeDelete(delete, hubDeleted: 0)
        try await uploadAll(store)
        #expect(try await commit(repair, 1, store) == repeated(acked: 2, queued: false))
        #expect(try await store.pendingPoints().isEmpty)
        #expect(try store.rowCount("watch_privacy_gap") == 0)
    }

    /// Old behaviour: the fix the stream held back was released without the break.
    @Test func theHeldFixTakesTheFlag() async throws {
        let store = try PhoneStore.inMemory(clock: clock.function)
        _ = try await commit(deleted, 1, store)
        _ = try await commit([following[0]], 2, store, end: false)
        _ = try await store.deleteLocally(.day(day1))
        _ = try await commit(repair, 1, store)
        _ = try await commit([], 3, store)
        let pending = try await store.pendingPoints()
        #expect(pending.map(\.timestamp) == [following[0].timestamp])
        #expect(pending.map(\.breakBefore) == [true])
    }

    /// The successor is in a batch held above a gap when the copy comes. Old behaviour: released without the break.
    @Test func aBatchAlreadyHeldAboveAGapGetsTheOwedBreak() async throws {
        let store = try PhoneStore.inMemory(clock: clock.function)
        _ = try await commit(deleted, 1, store)
        _ = try await commit(following, 3, store)
        _ = try await store.deleteLocally(.day(day1))
        _ = try await commit(repair, 1, store)
        _ = try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 2)
        #expect(try await store.pendingPoints().map(\.breakBefore) == [true, false])
    }

    /// Old behaviour: no point of either install took the break.
    @Test func onlyTheSameInstallTakesTheFlag() async throws {
        let store = try PhoneStore.inMemory(clock: clock.function)
        let other = makePoint(86_450, metresNorth: 1000, source: .watch)
        _ = try await commit(deleted, 1, store)
        _ = try await store.pointSink.commit([other], origin: watchOrigin(1, install: UUID()), endOfStream: true)
        _ = try await commit(following, 2, store)
        _ = try await store.deleteLocally(.day(day1))
        _ = try await commit(repair, 1, store)
        let pending = try await store.pendingPoints()
        #expect(pending.map(\.timestamp) == ([other] + following).map(\.timestamp))
        #expect(pending.map(\.breakBefore) == [false, true, false])
    }

    /// A sent managed fix and a withdrawn one may not go again. Old behaviour: the later fix got no break, and with
    /// no later fix the stream owed none.
    @Test(arguments: [false, true])
    func aFixThatMayNotBeSentAgainIsPassedOver(laterFix: Bool) async throws {
        let store = try PhoneStore.inMemory(clock: clock.function)
        _ = try await commit(deleted, 1, store)
        _ = try await commit(following, 2, store)
        try await uploadAll(store)
        try await store.writer.write { [following] db in
            try db.execute(sql: """
                INSERT INTO point_input_position (point_id, recovery_identity, generation, revision)
                SELECT id, 'test-hub', 1, 5 FROM point WHERE t_ms = ?
                """, arguments: [following[0].timestamp.storeMilliseconds])
            try db.execute(sql: "UPDATE point SET upload_withdrawn = 1 WHERE t_ms = ?",
                           arguments: [following[1].timestamp.storeMilliseconds])
        }
        let last = makePoint(86_600, metresNorth: 400, source: .watch)
        if laterFix { _ = try await commit([last], 3, store) }
        _ = try await store.deleteLocally(.day(day1))

        _ = try await commit(repair, 1, store)
        if !laterFix {
            #expect(try await store.pendingPoints().isEmpty, "nothing that may not go is queued")
            _ = try await commit([last], 3, store)
        }
        let pending = try await store.pendingPoints()
        #expect(pending.map(\.timestamp) == [last.timestamp])
        #expect(pending.map(\.breakBefore) == [true])
    }
}
