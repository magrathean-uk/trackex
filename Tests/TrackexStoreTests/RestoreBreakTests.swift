import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// The breaks a restore sets where a deleted area cut a route: only between neighbours of one source and civil day.
@Suite struct RestoreBreakTests {
    private struct Stored: Equatable {
        var breakBefore: Bool
        var keep: Bool
    }

    private func fix(_ seconds: TimeInterval, metresNorth: Double, offsetMinutes: Int = 0) -> Point {
        var point = makePoint(seconds, metresNorth: metresNorth)
        point.utcOffsetMinutes = offsetMinutes
        return point
    }

    /// The flags and vertices of every point, in time order.
    private func flags(_ store: PhoneStore) async throws -> [Stored] {
        try await store.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT break_before, keep FROM point ORDER BY t_ms").map {
                Stored(breakBefore: $0["break_before"], keep: $0["keep"])
            }
        }
    }

    private func send(_ store: PhoneStore) async throws {
        while let batch = try await store.formBatch() {
            try await store.markInFlight(batch.id)
            try store.withCurrentBatch(batch.id) { _ in }
            try await store.acknowledgeBatch(batch.id)
        }
    }

    /// Records and sends `route`, deletes the empty area around 150 m north a day later, then restores twice.
    private func restored(_ route: [Point]) async throws -> [Stored] {
        let clock = TestClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        _ = try await store.pointSink.commit(route, origin: .phone, endOfStream: true)
        try await send(store)
        clock.set(Date(timeIntervalSince1970: noonDay1 + 86_400))
        let area = ZoneCircle(centre: Coordinate(latitude: north(150), longitude: baseLon), radiusMetres: 50)
        let delete = try await store.deleteLocally(.area(area))
        try await store.markInFlight(delete.id.rawValue)
        try await store.acknowledgeDelete(delete.id.rawValue, hubDeleted: 0)

        #expect(try await store.queueStoredPoints() == route.count)
        let first = try await flags(store)
        #expect(try await store.queueStoredPoints() == 0, "what is already waiting is not added again")
        try await send(store)
        #expect(try await store.operations().isEmpty)
        #expect(try await store.pendingPoints().isEmpty)

        #expect(try await store.queueStoredPoints() == route.count)
        #expect(try await flags(store) == first, "a repeated restore changes no flag or vertex")
        try await send(store)
        #expect(try await store.pendingPoints().isEmpty)
        return first
    }

    /// Days 2, 1, 2 by offset: the two points of day 2 are neighbours, the point of day 1 between them is not.
    @Test func anOffsetChangeDoesNotJoinPointsOfDifferentDays() async throws {
        let route = [
            fix(0, metresNorth: 0, offsetMinutes: 720), fix(10, metresNorth: 300),
            fix(20, metresNorth: 0, offsetMinutes: 720)
        ]
        #expect(route.map(\.day) == [day2, day1, day2])
        let untouched = Stored(breakBefore: false, keep: false)
        #expect(try await restored(route) == [untouched, untouched, untouched])
    }

    @Test func noEdgeIsJudgedAcrossMidnight() async throws {
        let route = [fix(43_195, metresNorth: 0), fix(43_205, metresNorth: 300)]
        #expect(route.map(\.day) == [day1, day2])
        let untouched = Stored(breakBefore: false, keep: false)
        #expect(try await restored(route) == [untouched, untouched])
    }

    @Test func aCrossingWithinOneDayBreaksAndKeepsBothEnds() async throws {
        let route = [fix(0, metresNorth: 0), fix(10, metresNorth: 300)]
        #expect(try await restored(route) == [
            Stored(breakBefore: false, keep: true), Stored(breakBefore: true, keep: true)
        ])
    }

    /// The neighbour on the same day is found past a point of another day.
    @Test func aCrossingBetweenSameDayNeighboursBreaksPastAnotherDay() async throws {
        let route = [
            fix(0, metresNorth: 0, offsetMinutes: 720), fix(10, metresNorth: 0),
            fix(20, metresNorth: 300, offsetMinutes: 720)
        ]
        #expect(try await restored(route) == [
            Stored(breakBefore: false, keep: true), Stored(breakBefore: false, keep: false),
            Stored(breakBefore: true, keep: true)
        ])
    }
}
