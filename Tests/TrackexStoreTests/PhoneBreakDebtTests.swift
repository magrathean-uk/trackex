import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// What a direct phone commit keeps in its filter state: no deleted position, and every break it came to owe.
@Suite struct PhoneBreakDebtTests {
    private let area = ZoneCircle(centre: Coordinate(latitude: north(0), longitude: baseLon), radiusMetres: 50)

    private func seconds(_ points: [Point]) -> [Int] {
        points.map { Int($0.timestamp.timeIntervalSince1970 - noonDay1) }
    }

    private func stateSeconds(_ store: PhoneStore) async throws -> [Int] {
        seconds(try await store.writer.read { db in try FilterStateRows.points(db) })
    }

    private func commit(_ points: [Point], endOfStream: Bool, _ store: PhoneStore) async throws -> PointSinkReceipt {
        try await store.pointSink.commit(points, origin: .phone, endOfStream: endOfStream)
    }

    /// Failing condition before: the filter state kept the covered fix as its held and last raw point until a later
    /// commit released it.
    @Test(arguments: [false, true])
    func aDeletedFixIsNotKeptInTheFilterState(byArea: Bool) async throws {
        let store = try PhoneStore.inMemory(clock: TestClock().function)
        _ = try await store.deleteLocally(byArea ? .area(area) : .day(day1))

        let receipt = try await commit([makePoint(-60)], endOfStream: false, store)

        #expect(receipt.droppedByTombstone == 1 && receipt.stored == 0)
        #expect(try await stateSeconds(store).isEmpty)
    }

    /// With `endOfStream`, failing condition before: nothing was stored after the removed fix to take its break, so
    /// the next one was joined to the route. Without it, the early removal has to owe what the later release did.
    @Test(arguments: [false, true])
    func theFixAfterARemovedTailStartsANewSegmentOnce(endOfStream: Bool) async throws {
        let database = try TempDatabase()
        let clock = TestClock()
        do {
            let store = try database.open(clock: clock)
            _ = try await store.deleteLocally(.area(area))
            _ = try await commit([makePoint(-120, metresNorth: 200)], endOfStream: false, store)
            _ = try await commit([makePoint(-60)], endOfStream: endOfStream, store)
            #expect(try await stateSeconds(store).isEmpty)
        }
        let store = try database.open(clock: clock)
        _ = try await commit([makePoint(60, metresNorth: 200)], endOfStream: false, store)
        _ = try await commit([makePoint(70, metresNorth: 215)], endOfStream: true, store)

        let pending = try await store.pendingPoints()
        #expect(seconds(pending) == [-120, 60, 70])
        #expect(pending.map(\.breakBefore) == [false, true, false])
    }

    private func sendManaged(_ store: PhoneStore) async throws {
        let position = HubRecoveryPosition(identity: "test-hub", generation: 1, revision: 5)
        _ = try await store.pointSink(managedInputPosition: { position })
            .commit([makePoint(0)], origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        try store.withCurrentBatchAndInput(batch.id) { _, _, _, _, _ in }
        try await store.acknowledgeBatch(batch.id)
    }

    private var repeatedWithBreak: Point {
        var point = makePoint(0)
        point.breakBefore = true
        return point
    }

    /// The sent managed fix comes again with a break, so no stored point can carry it. Failing condition before: the
    /// commit saved its own filter state over the debt, and the next fix was joined to the route.
    @Test(arguments: [false, true])
    func aBreakOfARepeatedSentFixSurvivesTheCommitsStateSave(sameCommit: Bool) async throws {
        let store = try PhoneStore.inMemory()
        try await sendManaged(store)
        let again = repeatedWithBreak
        let next = makePoint(10, metresNorth: 15)

        if sameCommit {
            _ = try await commit([again, next], endOfStream: false, store)
        } else {
            _ = try await commit([again], endOfStream: true, store)
            _ = try await commit([next], endOfStream: false, store)
        }
        _ = try await commit([makePoint(20, metresNorth: 30)], endOfStream: true, store)

        let pending = try await store.pendingPoints()
        #expect(seconds(pending) == [10, 20], "the sent managed fix is not queued again")
        #expect(pending.map(\.breakBefore) == [true, false])
    }

    @Test func aCommitCutOffAtItsStateSaveKeepsNoDebt() async throws {
        let database = try TempDatabase()
        do {
            try await sendManaged(try database.open())
        }
        let again = repeatedWithBreak
        let probe = FaultProbe(.filterStateWritten)
        do {
            let store = try database.open(fault: probe.hook)
            await #expect(throws: InjectedAbort.self) { try await commit([again], endOfStream: true, store) }
            #expect(probe.didFire)
        }
        let store = try database.open()
        let state = try await store.writer.read { db in try FilterStateRows.load("phone", db) }
        #expect(state == ZoneFilterState())
    }
}
