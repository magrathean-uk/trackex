import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// Removed fixes timed at or after their deletion, which no tombstone covers, and the cutoff of held Watch fixes.
@Suite struct DeletionEvidenceTests {
    private let area = ZoneCircle(centre: Coordinate(latitude: north(0), longitude: baseLon), radiusMetres: 50)
    private let renewed = UUID(uuidString: "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D")!
    private let renewedAgain = UUID(uuidString: "1B2C3D4E-5F6A-4B7C-8D9E-0F1A2B3C4D5E")!

    private func target(byArea: Bool) -> DeletionTarget { byArea ? .area(area) : .day(day1) }

    @Test(arguments: [false, true], [0.0, 90.0])
    func aRemovedClockAheadFixStaysOutAfterReinstallRestoreAndRepair(byArea: Bool, ahead: Double) async throws {
        let database = try TempDatabase()
        let clock = TestClock()
        let removed = makePoint(ahead, source: .watch)
        do {
            let store = try database.open(clock: clock)
            _ = try await store.pointSink.commit([removed], origin: watchOrigin(1), endOfStream: true)
            let ticket = try await store.deleteLocally(target(byArea: byArea))
            #expect(ticket.localDeleted == 1)
            _ = try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 4), requestedAt: clock.now)
            try await store.markInFlight(ticket.id.rawValue)
            try await store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 1)
        }

        let store = try database.open(clock: clock)
        let replay = try await store.pointSink.commit([removed], origin: watchOrigin(1, install: renewed), endOfStream: true)
        #expect(replay.stored == 0)
        #expect(replay.ackedSeq == 1, "the batch is still acknowledged")
        #expect(try store.rowCount("point") == 0)
        #expect(try store.rowCount("pending_upload") == 0)
        #expect(try store.rowCount("watch_privacy_gap") == (byArea ? 1 : 0))

        // A later fix is kept, and so is another source's point of the same time.
        let later = makePoint(ahead + 30, metresNorth: 5, source: .watch)
        let kept = try await store.pointSink.commit([later], origin: watchOrigin(2, install: renewed), endOfStream: true)
        #expect(kept.stored == 1)
        let phone = makePoint(ahead, metresNorth: 5)
        #expect(try await store.pointSink.commit([phone], origin: .phone, endOfStream: true).stored == 1)
        if byArea {
            let pending = try await store.pendingPoints()
            #expect(pending.contains { $0.source == .watch && $0.breakBefore }, "no line across the deleted area")
        }

        clock.set(clock.now.addingTimeInterval(600))
        #expect(try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 2), requestedAt: clock.now))
        let late = try await store.pointSink.commit(
            [removed], origin: watchOrigin(1, install: renewedAgain), endOfStream: true)
        #expect(late.stored == 0)
        _ = try await store.queueStoredPoints()
        #expect(try await store.pendingPoints().map(\.timestamp).sorted() == [phone.timestamp, later.timestamp])
    }

    @Test func aHeldReplayOfARemovedFixIsNotStoredWhenReleased() async throws {
        let store = try PhoneStore.inMemory(clock: TestClock().function)
        let removed = makePoint(90, source: .watch)
        _ = try await store.pointSink.commit([removed], origin: watchOrigin(1), endOfStream: true)
        _ = try await store.deleteLocally(.day(day1))
        _ = try await store.pointSink.commit([removed], origin: watchOrigin(2, install: renewed), endOfStream: true)
        let receipt = try await store.pointSink.commit(
            [makePoint(-86_400, source: .watch)], origin: watchOrigin(1, install: renewed), endOfStream: false)
        #expect(receipt.ackedSeq == 2)
        #expect(try await store.pendingPoints().allSatisfy { $0.timestamp != removed.timestamp })
    }

    @Test func theEvidenceHoldsNoPosition() async throws {
        let store = try PhoneStore.inMemory(clock: TestClock().function)
        _ = try await store.pointSink.commit([makePoint(90, source: .watch)], origin: watchOrigin(1), endOfStream: true)
        _ = try await store.deleteLocally(.area(area))
        let columns = try await store.writer.read { db in try db.columns(in: "deleted_fix").map(\.name) }
        #expect(columns == ["t_ms", "source", "day", "area"])
        #expect(try store.rowCount("deleted_fix") == 1)
    }

    /// A fix older than the deletion needs no key: the tombstone covers it.
    @Test(arguments: [false, true])
    func onlyFixesTheTombstoneCannotCoverAreKept(byArea: Bool) async throws {
        let store = try PhoneStore.inMemory(clock: TestClock().function)
        _ = try await store.pointSink.commit([makePoint(-60)], origin: .phone, endOfStream: true)
        #expect(try await store.deleteLocally(target(byArea: byArea)).localDeleted == 1)
        #expect(try store.rowCount("deleted_fix") == 0)
    }

    @Test(arguments: [false, true], [StoreStep.matchingPointsDeleted, .deleteOperationQueued, .tombstoneWritten])
    func aDeleteCutOffRollsItsEvidenceBackAndRetries(byArea: Bool, step: StoreStep) async throws {
        let database = try TempDatabase()
        let fix = makePoint(90, source: .watch)
        let probe = FaultProbe(step)
        do {
            let store = try database.open(fault: probe.hook)
            _ = try await store.pointSink.commit([fix], origin: watchOrigin(1), endOfStream: true)
            await #expect(throws: InjectedAbort.self) { try await store.deleteLocally(target(byArea: byArea)) }
            #expect(probe.didFire)
            #expect(try store.rowCount("deleted_fix") == 0)
            #expect(try store.rowCount("point") == 1)
        }
        let store = try database.open()
        #expect(try await store.deleteLocally(target(byArea: byArea)).localDeleted == 1)
        let replay = try await store.pointSink.commit([fix], origin: watchOrigin(1, install: renewed), endOfStream: true)
        #expect(replay.stored == 0)
    }

    private struct Delivered: Equatable {
        var milliseconds: Int64
        var breakBefore: Bool
        var positioned: Bool
    }

    private func delivered(_ store: PhoneStore) async throws -> [Delivered] {
        try await store.writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT p.t_ms, p.break_before, a.point_id IS NOT NULL AS positioned
                FROM point p LEFT JOIN point_input_position a ON a.point_id = p.id ORDER BY p.t_ms
                """).map { Delivered(milliseconds: $0["t_ms"], breakBefore: $0["break_before"], positioned: $0["positioned"]) }
        }
    }

    /// A cutoff a quarter of a millisecond after a fix excludes it, delivered at once or held over a relaunch.
    @Test func aHeldFixMeetsTheSameCutoffAsADirectOne() async throws {
        let position = HubRecoveryPosition(identity: "test-hub", generation: 1, revision: 5)
        let acceptance = HubInputAcceptance(
            position: position, recordedAtOrAfter: Date(timeIntervalSince1970: noonDay1 + 10.00025))
        func sink(_ store: PhoneStore) -> GRDBPointSink {
            GRDBPointSink(store: store, managedInputAcceptance: { acceptance })
        }
        let first = [makePoint(0, source: .watch)]
        let second = [makePoint(10, metresNorth: 15, source: .watch), makePoint(20, metresNorth: 30, source: .watch)]

        let direct = try PhoneStore.inMemory()
        #expect(try await sink(direct).commit(first, origin: watchOrigin(1), endOfStream: false).ackedSeq == 1)
        #expect(try await sink(direct).commit(second, origin: watchOrigin(2), endOfStream: true).ackedSeq == 2)

        let database = try TempDatabase()
        do {
            let store = try database.open()
            #expect(try await sink(store).commit(second, origin: watchOrigin(2), endOfStream: true).ackedSeq == 0)
        }
        let reopened = try database.open()
        #expect(try await sink(reopened).commit(first, origin: watchOrigin(1), endOfStream: false).ackedSeq == 2)

        let expected = try await delivered(direct)
        #expect(expected.map(\.positioned) == [false, false, true])
        #expect(expected.map(\.breakBefore) == [false, false, true])
        #expect(try await delivered(reopened) == expected)
        let again = try await sink(reopened).commit(second, origin: watchOrigin(2), endOfStream: true)
        #expect(again.repeatedBatch)
        #expect(again.ackedSeq == 2)
    }
}
