import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// A batch an older build held, older than what its stream has stored since and ending in a fix without a day that
/// carries a break (#74). Releasing it must leave the newer route whole.
@Suite struct LateDatelessBatchTests {
    enum Arrival: CaseIterable, Sendable { case gapClose, floorRaise, belowFloor }

    /// A late batch ending in a fix a zone withholds: the break belongs on the fix that follows it, not on the
    /// newer stream's next one. Failing conditions before: the newer stream's next point carried it, and with
    /// `endOfStream` false the late batch also replaced the newer stream's checkpoint, losing its held point.
    @Test(arguments: Arrival.allCases, [false, true])
    func aLateBatchKeepsItsTrailingBreak(arrival: Arrival, endOfStream: Bool) async throws {
        let store = try PhoneStore.inMemory()
        let zone = ZoneCircle(centre: Coordinate(latitude: north(2_000), longitude: baseLon), radiusMetres: 50)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Synthetic", circle: zone))
        let newer = track(from: 1_000, count: 6, startMetres: 1_000, source: .watch)
        let older = track(from: 0, count: 2, source: .watch)
        // Outside the rim by less than its 5 m accuracy, so no rim point is made for it on any path.
        let late = older + [makePoint(20, metresNorth: 1_948, source: .watch)]
        let sink = store.pointSink
        _ = try await sink.commit(Array(newer[0..<2]), origin: watchOrigin(1), endOfStream: false)
        switch arrival {
        case .gapClose:
            _ = try await sink.commit(late, origin: watchOrigin(3), endOfStream: endOfStream)
            _ = try await sink.commit(Array(newer[2..<4]), origin: watchOrigin(2), endOfStream: false)
        case .floorRaise:
            _ = try await sink.commit(late, origin: watchOrigin(3), endOfStream: endOfStream)
            _ = try await sink.raiseFloor(installID: watchInstall, ackedThrough: 3)
            _ = try await sink.commit(Array(newer[2..<4]), origin: watchOrigin(4), endOfStream: false)
        case .belowFloor:
            _ = try await sink.raiseFloor(installID: watchInstall, ackedThrough: 3)
            _ = try await sink.commit(late, origin: watchOrigin(2), endOfStream: endOfStream)
            _ = try await sink.commit(Array(newer[2..<4]), origin: watchOrigin(4), endOfStream: false)
        }
        _ = try await sink.commit(Array(newer[4...]), origin: watchOrigin(arrival == .gapClose ? 4 : 5), endOfStream: true)

        let pending = try await store.pendingPoints().sorted { $0.timestamp < $1.timestamp }
        #expect(pending.map(\.timestamp) == (older + newer).map(\.timestamp))
        #expect(pending.map(\.breakBefore) == [false, false, true, false, false, false, false, false])
    }

    @Test func releasingItBreaksTheOldRouteAndNotTheNewerOne() async throws {
        let database = try TempDatabase()
        let clock = TestClock()
        let newer = track(from: 1000, count: 4, startMetres: 1000, source: .watch)
        let older = track(from: 0, count: 2, source: .watch)
        // 0001-01-01T00:00:10Z is still the year before at -60 minutes.
        var dateless = Point(
            timestamp: Date(timeIntervalSince1970: -62_135_596_790), utcOffsetMinutes: -60, latitude: north(30),
            longitude: baseLon, altitude: nil, horizontalAccuracy: 5, speed: 5, course: 0, source: .watch)
        dateless.breakBefore = true
        let held = older + [dateless]
        do {
            let store = try database.open(clock: clock)
            _ = try await store.pointSink.commit(Array(newer[0..<2]), origin: watchOrigin(1), endOfStream: true)
            _ = try await store.pointSink.commit(held, origin: watchOrigin(3), endOfStream: true)
            // The older build's row: the plain point array, with no flags.
            let legacy = try JSONEncoder().encode(held)
            try await store.writer.write { db in
                try db.execute(sql: "UPDATE watch_held SET points = ?", arguments: [legacy])
            }
        }
        clock.set(clock.now.addingTimeInterval(GRDBPointSink.heldLimit + 1))
        do {
            let store = try database.open(clock: clock)
            #expect(try store.rowCount("watch_held") == 0)
            #expect(try store.rowCount("point") == 4, "the fix without a day is not stored")
        }
        let store = try database.open(clock: clock)
        let retry = try await store.pointSink.commit(held, origin: watchOrigin(3), endOfStream: true)
        #expect(retry == PointSinkReceipt(ackedSeq: 1, repeatedBatch: true))
        let closing = try await store.pointSink.commit(Array(newer[2...]), origin: watchOrigin(2), endOfStream: true)
        #expect(closing.stored == 2 && closing.ackedSeq == 3)

        let pending = try await store.pendingPoints().sorted { $0.timestamp < $1.timestamp }
        #expect(pending.map(\.timestamp) == (older + newer).map(\.timestamp))
        #expect(pending.map(\.breakBefore) == [true, false, false, false, false, false])
    }
}
