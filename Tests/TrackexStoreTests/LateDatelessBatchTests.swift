import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// A batch an older build held, older than what its stream has stored since and ending in a fix without a day that
/// carries a break (#74). Releasing it must leave the newer route whole.
@Suite struct LateDatelessBatchTests {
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
