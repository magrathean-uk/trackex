import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// A delivery reads and decodes its stream's filter state once, however many of its steps use it.
@Suite struct FilterStateReadTests {
    private final class Counter: Sendable {
        private let reads = Mutex(0)

        func record(_ sql: String) {
            if sql.hasPrefix("SELECT state FROM filter_state") { reads.withLock { $0 += 1 } }
        }

        /// The reads since the last call.
        func take() -> Int {
            reads.withLock { count in
                defer { count = 0 }
                return count
            }
        }
    }

    private func counted() async throws -> (PhoneStore, Counter) {
        let store = try PhoneStore.inMemory()
        let counter = Counter()
        try await store.writer.write { db in db.trace { counter.record("\($0)") } }
        return (store, counter)
    }

    @Test func aPhoneDeliveryReadsTheFilterStateOnce() async throws {
        let (store, counter) = try await counted()
        for start in [0.0, 100] {
            _ = try await store.pointSink.commit(track(from: start, count: 3), origin: .phone, endOfStream: false)
            #expect(counter.take() == 1, "from \(start)")
        }
        _ = try await store.pointSink.preview(track(from: 200, count: 3), origin: .phone)
        #expect(counter.take() == 1, "a preview reads it afresh")
    }

    @Test func aWatchDeliveryReadsTheFilterStateOnceInOrderAndLate() async throws {
        let (store, counter) = try await counted()
        func deliver(_ seq: Int, from start: TimeInterval) async throws {
            _ = try await store.pointSink.commit(
                track(from: start, count: 3, source: .watch), origin: watchOrigin(seq), endOfStream: true)
        }
        try await deliver(1, from: 1_000)
        #expect(counter.take() == 1, "no row yet")
        try await deliver(2, from: 1_100)
        #expect(counter.take() == 1, "in order")

        _ = try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 5)
        _ = counter.take()
        try await deliver(4, from: 0)
        #expect(counter.take() == 1, "late")
        let checkpoint = try await store.writer.read { db in
            try FilterStateRows.checkpoint(GRDBPointSink.streamKey(watchOrigin(1)), db)
        }
        #expect(checkpoint.watermark == makePoint(1_120).timestamp.storeMilliseconds, "a late batch leaves the stream's edge")
        #expect(checkpoint.state.previousRaw?.timestamp == makePoint(1_120).timestamp)
    }

    /// A row that cannot be read refuses the delivery whole, as before: nothing stored, nothing acknowledged.
    @Test func anUnreadableStateRefusesTheDeliveryAndAnOlderRowWithoutAWatermarkStillTellsLateness() async throws {
        let store = try PhoneStore.inMemory()
        let origin = watchOrigin(1)
        let stream = GRDBPointSink.streamKey(origin)
        try await store.writer.write { db in
            try db.execute(sql: "INSERT INTO filter_state (stream, state) VALUES (?, X'7B')", arguments: [stream])
        }
        let points = track(from: 1_000, count: 3, source: .watch)
        await #expect(throws: DecodingError.self) {
            _ = try await store.pointSink.commit(points, origin: origin, endOfStream: true)
        }
        #expect(try store.rowCount("point") == 0)
        #expect(try await store.pointSink.ackedSeq(installID: watchInstall) == 0)

        struct Older: Encodable {
            var previousRaw: Point
            var previousRawInside = false
        }
        let older = try JSONEncoder().encode(Older(previousRaw: points[2]))
        try await store.writer.write { db in
            try db.execute(sql: "UPDATE filter_state SET state = ? WHERE stream = ?", arguments: [older, stream])
        }
        let watermark = try await store.writer.read { db in try FilterStateRows.checkpoint(stream, db).watermark }
        #expect(watermark == points[2].timestamp.storeMilliseconds)
        #expect(GRDBPointSink.isLate([points[0]], watermark: watermark))
        #expect(!GRDBPointSink.isLate([makePoint(2_000, source: .watch)], watermark: watermark))
        #expect(!GRDBPointSink.isLate([points[0]], watermark: nil))
    }
}
