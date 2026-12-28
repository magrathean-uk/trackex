import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// A point with no day (#74) never reaches the `day` column: it is left out, and the rest of its delivery is
/// stored, acknowledged and retried as usual.
@Suite struct PointCalendarRangeStoreTests {
    /// 9999-12-31T23:00:00Z: at +60 minutes this is already the year after.
    private static let edge: TimeInterval = 253_402_297_200

    private func point(_ seconds: TimeInterval, offset: Int, metresNorth: Double = 0, source: PointSource = .phone) -> Point {
        Point(
            timestamp: Date(timeIntervalSince1970: Self.edge + seconds), utcOffsetMinutes: offset,
            latitude: north(metresNorth), longitude: baseLon, altitude: nil, horizontalAccuracy: 5, speed: 5, course: 0,
            source: source)
    }

    @Test func aFixWithoutADayIsLeftOutAndItsBreakPassesOn() async throws {
        let store = try PhoneStore.inMemory()
        var impossible = point(10, offset: 60, metresNorth: 15)
        impossible.breakBefore = true
        let good = [point(-10, offset: 60), point(20, offset: 0, metresNorth: 30)]
        let receipt = try await store.pointSink.commit([good[0], impossible, good[1]], origin: .phone, endOfStream: true)
        #expect(receipt.stored == 2 && receipt.droppedWithoutDate == 1)
        let stored = try await store.pendingPoints()
        #expect(stored.map(\.timestamp) == good.map(\.timestamp))
        #expect(stored.map(\.breakBefore) == [false, true])
        #expect(stored.allSatisfy { $0.day == LocalDay("9999-12-31") })
    }

    @Test func aBreakOwedAtTheEndOfADeliveryReachesTheNextOne() async throws {
        let store = try PhoneStore.inMemory()
        var impossible = point(0, offset: 60)
        impossible.breakBefore = true
        let first = try await store.pointSink.commit([point(-10, offset: 60), impossible], origin: .phone, endOfStream: true)
        #expect(first.stored == 1 && first.droppedWithoutDate == 1)
        let next = try await store.pointSink.commit([point(20, offset: 0)], origin: .phone, endOfStream: true)
        #expect(next.stored == 1)
        #expect(try await store.pendingPoints().map(\.breakBefore) == [false, true])
    }

    /// Live recording, one fix in each commit: the filter holds the next fix back while the one without a day is
    /// left out, and the break goes onto that one, not onto the fix after it.
    @Test func inLiveRecordingTheBreakGoesOntoTheVeryNextFix() async throws {
        let store = try PhoneStore.inMemory()
        var impossible = point(0, offset: 60, metresNorth: 15)
        impossible.breakBefore = true
        let fixes = [point(-10, offset: 60), impossible, point(20, offset: 0, metresNorth: 30),
                     point(30, offset: 0, metresNorth: 45), point(40, offset: 0, metresNorth: 60)]
        for fix in fixes { _ = try await store.pointSink.commit([fix], origin: .phone, endOfStream: false) }
        _ = try await store.pointSink.commit([], origin: .phone, endOfStream: true)
        #expect(try await store.pendingPoints().map(\.breakBefore) == [false, true, false, false])
    }

    /// A batch below the watermark leaves the stream where it was: a break lost at its end is not owed further on.
    @Test func aLateBatchDoesNotBreakTheNewerRoute() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 1)
        let newer = track(from: 0, count: 4, source: .watch)
        _ = try await store.pointSink.commit(Array(newer[0..<2]), origin: watchOrigin(2), endOfStream: true)
        var impossible = Point(
            timestamp: Date(timeIntervalSince1970: -62_135_596_790), utcOffsetMinutes: -60, latitude: north(0),
            longitude: baseLon, altitude: nil, horizontalAccuracy: 5, speed: 5, course: 0, source: .watch)
        impossible.breakBefore = true
        let late = try await store.pointSink.commit([impossible], origin: watchOrigin(1), endOfStream: true)
        #expect(late.stored == 0 && late.droppedWithoutDate == 1)
        _ = try await store.pointSink.commit(Array(newer[2...]), origin: watchOrigin(3), endOfStream: true)
        #expect(try await store.pendingPoints().map(\.breakBefore) == [false, false, false, false])
    }

    /// The generated point of the review: both raw fixes stay, and nothing already stored is touched.
    @Test func aZoneAtTheEndOfTheCalendarLeavesHistoryIntact() async throws {
        let store = try PhoneStore.inMemory()
        let before = track(from: 0, count: 3)
        _ = try await store.pointSink.commit(before, origin: .phone, endOfStream: true)
        let zone = ZoneCircle(centre: Coordinate(latitude: north(300), longitude: baseLon), radiusMetres: 100)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Edge", circle: zone))
        let ends = [point(-10, offset: 60), point(50, offset: 0, metresNorth: 600)]
        let receipt = try await store.pointSink.commit(ends, origin: .phone, endOfStream: true)
        #expect(receipt.stored == 3)
        let stored = try await store.pendingPoints()
        #expect(Array(stored.prefix(3)) == before)
        #expect(stored.suffix(3).map(\.synthetic) == [false, true, false])
        #expect(stored.suffix(3).allSatisfy { $0.day == LocalDay("9999-12-31") })
    }

    /// Aborted once the points are written, the delivery leaves nothing behind; sent again, it stores what it can.
    @Test func anInterruptedCommitStoresTheRestOnTheRetry() async throws {
        let db = try TempDatabase()
        let points = [point(-10, offset: 60), point(10, offset: 60, metresNorth: 15), point(20, offset: 0, metresNorth: 30)]
        let probe = FaultProbe(.pointsWritten)
        do {
            let store = try db.open(fault: probe.hook)
            await #expect(throws: InjectedAbort.self) {
                try await store.pointSink.commit(points, origin: watchOrigin(1), endOfStream: true)
            }
            #expect(probe.didFire)
        }
        let store = try db.open()
        #expect(try store.rowCount("point") == 0)
        #expect(try await store.pointSink.ackedSeq(installID: watchInstall) == 0, "nothing was acknowledged")
        let receipt = try await store.pointSink.commit(points, origin: watchOrigin(1), endOfStream: true)
        #expect(receipt.stored == 2 && receipt.droppedWithoutDate == 1 && receipt.ackedSeq == 1)
    }

    /// A batch an earlier build held above a gap may carry such a point, with a day delete to compare it with.
    @Test func aHeldBatchIsReleasedWithoutThePointThatHasNoDay() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit([makePoint(-60, source: .watch)], origin: watchOrigin(1), endOfStream: true)
        _ = try await store.deleteLocally(.day(day2))
        // 0001-01-01T00:00:10Z is still the year before at -60 minutes; an hour later it is not.
        let early = [10, 3_610].map { point($0 - 62_135_596_800 - Self.edge, offset: -60, source: .watch) }
        let held = try await store.pointSink.commit(early, origin: watchOrigin(3), endOfStream: true)
        #expect(held.stored == 0 && held.ackedSeq == 1)
        let closed = try await store.pointSink.commit(
            [makePoint(0, metresNorth: 15, source: .watch)], origin: watchOrigin(2), endOfStream: true)
        #expect(closed.stored == 2 && closed.droppedWithoutDate == 1 && closed.ackedSeq == 3)
        #expect(try await store.pendingPoints().filter { $0.day == LocalDay("0001-01-01") }.count == 1)
    }
}
