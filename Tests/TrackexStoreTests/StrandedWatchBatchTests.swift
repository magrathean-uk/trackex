import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// Watch batches held above a gap that nothing closes, because the Watch was replaced or lost its app.
@Suite struct StrandedWatchBatchTests {
    private let replacement = UUID()

    private func batch(_ seq: Int) -> [Point] {
        track(from: Double(seq) * 100, count: 3, startMetres: Double(seq) * 100, source: .watch)
    }

    /// Batch 1 committed; 3 and 5 held above the gaps at 2 and 4.
    private func seed(_ store: PhoneStore) async throws {
        for seq in [1, 3, 5] {
            #expect(try await store.pointSink.commit(batch(seq), origin: watchOrigin(seq), endOfStream: true).ackedSeq == 1)
        }
        #expect(try store.rowCount("watch_held") == 2)
    }

    @Test func aBatchFromAnotherWatchReleasesWhatTheOldOneLeftWithABreakAtEachGap() async throws {
        let store = try PhoneStore.inMemory()
        try await seed(store)
        let receipt = try await store.pointSink.commit(
            batch(9), origin: watchOrigin(1, install: replacement), endOfStream: true)
        #expect(receipt.ackedSeq == 1)
        #expect(receipt.stored == 9, "its own three points and the six that were held")
        #expect(try store.rowCount("watch_held") == 0)
        let broken = try await store.pendingPoints().filter(\.breakBefore).map(\.timestamp).sorted()
        #expect(broken == [batch(3)[0].timestamp, batch(5)[0].timestamp])
    }

    /// The Watch deletes what is acknowledged, so the acknowledgement stays below the batch the phone never had.
    @Test func theMissingBatchIsNeitherAcknowledgedUnseenNorRefusedWhenItArrives() async throws {
        let store = try PhoneStore.inMemory()
        try await seed(store)
        _ = try await store.pointSink.commit(batch(9), origin: watchOrigin(1, install: replacement), endOfStream: true)
        #expect(try await store.pointSink.ackedSeq(installID: watchInstall) == 1)
        #expect(try await store.pointSink.commit(batch(3), origin: watchOrigin(3), endOfStream: true).repeatedBatch)

        let two = try await store.pointSink.commit(batch(2), origin: watchOrigin(2), endOfStream: true)
        #expect(!two.repeatedBatch && two.stored == 3)
        #expect(two.ackedSeq == 3)
        #expect(try await store.pointSink.commit(batch(4), origin: watchOrigin(4), endOfStream: true).ackedSeq == 5)
    }

    @Test func aFloorPassesOverABatchReleasedEarlier() async throws {
        let store = try PhoneStore.inMemory()
        try await seed(store)
        _ = try await store.pointSink.commit(batch(9), origin: watchOrigin(1, install: replacement), endOfStream: true)
        let receipt = try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 4)
        #expect(receipt == PointSinkReceipt(ackedSeq: 5, floorRaised: true))
        #expect(try await store.pointSink.ackedSeq(installID: watchInstall) == 5)
    }

    @Test func aStoreOpenedADayLaterReleasesABatchNoOtherWatchReplaced() async throws {
        let database = try TempDatabase()
        let clock = TestClock()
        do { try await seed(database.open(clock: clock)) }
        clock.set(clock.now.addingTimeInterval(3600))
        do { #expect(try database.open(clock: clock).rowCount("watch_held") == 2, "the gap may still close") }

        clock.set(clock.now.addingTimeInterval(GRDBPointSink.heldLimit))
        let store = try database.open(clock: clock)
        #expect(try store.rowCount("watch_held") == 0)
        #expect(try store.rowCount("point") == 9)
        #expect(try store.rowCount("pending_upload") == 9)
        #expect(try await store.pointSink.ackedSeq(installID: watchInstall) == 1)
    }
}
