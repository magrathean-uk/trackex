import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// `PointSink.raiseFloor` (interface 7 schema 2, DEC-056): the watch's floor moves the stored `acked_seq` up and
/// releases the held batches, in one transaction.
@Suite struct FloorTests {
    private func batch(_ seq: Int) -> [Point] {
        track(from: Double(seq) * 100, count: 3, startMetres: Double(seq) * 100, source: .watch)
    }

    /// Batch 1 committed; 3, 5 and 7 held above the gap at 2.
    private func seeded(_ store: PhoneStore) async throws {
        let sink = store.pointSink
        #expect(try await sink.commit(batch(1), origin: watchOrigin(1), endOfStream: true).ackedSeq == 1)
        for seq in [3, 5, 7] {
            #expect(try await sink.commit(batch(seq), origin: watchOrigin(seq), endOfStream: true).ackedSeq == 1)
        }
        #expect(try store.rowCount("watch_held") == 3)
    }

    @Test func heldBatchesBelowTheFloorAndThoseThatFollowOnAreCommitted() async throws {
        let store = try PhoneStore.inMemory()
        try await seeded(store)
        let points = try store.rowCount("point")
        let receipt = try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 4)
        // 3 is below the floor; 5 follows on from 4; 7 stays held behind the gap at 6.
        #expect(receipt.floorRaised)
        #expect(receipt.ackedSeq == 5)
        #expect(receipt.stored == 6)
        #expect(try store.rowCount("point") == points + 6)
        #expect(try store.rowCount("watch_held") == 1)
        // 3 and 5 stay recorded: batch 2 was never committed here, so 1 is all this phone committed in sequence.
        #expect(try store.rowCount("watch_batch") == 2)
        #expect(try await store.pointSink.ackedSeq(installID: watchInstall) == 5)
        // The batch at 6 closes the last gap.
        let six = try await store.pointSink.commit(batch(6), origin: watchOrigin(6), endOfStream: true)
        #expect(six.ackedSeq == 7)
        #expect(try store.rowCount("watch_held") == 0)
    }

    @Test func aFloorNotAboveTheAckIsANoOpAndARepeatIsIdempotent() async throws {
        let store = try PhoneStore.inMemory()
        try await seeded(store)
        #expect(try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 1) == PointSinkReceipt(ackedSeq: 1))
        #expect(try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 0) == PointSinkReceipt(ackedSeq: 1))
        #expect(try store.rowCount("watch_held") == 3)

        #expect(try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 4).floorRaised)
        let points = try store.rowCount("point")
        let pending = try store.rowCount("pending_upload")
        let state = try store.filterStateBytes(watchOrigin(1))
        for floor in [4, 5, 3] {
            #expect(try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: floor) == PointSinkReceipt(ackedSeq: 5))
        }
        #expect(try store.rowCount("point") == points)
        #expect(try store.rowCount("pending_upload") == pending)
        #expect(try store.filterStateBytes(watchOrigin(1)) == state)
        // A batch this phone committed is a repeat, whether in sequence (1) or released by the floor (3, 5).
        for seq in [1, 3, 5] {
            let repeated = try await store.pointSink.commit(batch(seq), origin: watchOrigin(seq), endOfStream: true)
            #expect(repeated == PointSinkReceipt(ackedSeq: 5, repeatedBatch: true))
        }
    }

    /// The phone never discards a batch it has not committed itself: one at or below the floor (a retransmission
    /// still in flight after the phone lost its store) goes through the normal filtered path.
    @Test func aBatchAtOrBelowTheFloorThisPhoneNeverCommittedIsCommitted() async throws {
        let store = try PhoneStore.inMemory()
        #expect(try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 3).floorRaised)
        let three = try await store.pointSink.commit(batch(3), origin: watchOrigin(3), endOfStream: true)
        #expect(!three.repeatedBatch)
        #expect(three.ackedSeq == 3)
        #expect(three.stored > 0)
        #expect(try store.rowCount("pending_upload") == three.stored)
        // Now this phone committed it, so it is a repeat; 2 is not.
        let again = try await store.pointSink.commit(batch(3), origin: watchOrigin(3), endOfStream: true)
        #expect(again == PointSinkReceipt(ackedSeq: 3, repeatedBatch: true))
        let two = try await store.pointSink.commit(batch(2), origin: watchOrigin(2), endOfStream: true)
        #expect(!two.repeatedBatch && two.stored > 0 && two.ackedSeq == 3)
        // Once 1 arrives, 1...3 are all committed here and their records are pruned.
        let one = try await store.pointSink.commit(batch(1), origin: watchOrigin(1), endOfStream: true)
        #expect(!one.repeatedBatch && one.ackedSeq == 3)
        #expect(try store.rowCount("watch_batch") == 0)
        #expect(try await store.pointSink.commit(batch(2), origin: watchOrigin(2), endOfStream: true).repeatedBatch)
        #expect(try await store.pointSink.ackedSeq(installID: watchInstall) == 3)
    }

    /// The floor arrives first, then the retransmission: the order of delivery no longer decides survival.
    @Test func aRetransmissionAfterItsFloorKeepsItsPointsWhicheverArrivesFirst() async throws {
        for floorFirst in [true, false] {
            let store = try PhoneStore.inMemory()
            if floorFirst { _ = try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 3) }
            let receipt = try await store.pointSink.commit(batch(3), origin: watchOrigin(3), endOfStream: true)
            if !floorFirst { _ = try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 3) }
            #expect(!receipt.repeatedBatch)
            #expect(try store.rowCount("point") == batch(3).count, "floor first: \(floorFirst)")
            #expect(try await store.pointSink.ackedSeq(installID: watchInstall) == 3)
        }
    }

    @Test func aFloorThatWouldOverflowIsRefused() async throws {
        let store = try PhoneStore.inMemory()
        await #expect(throws: StoreError.self) {
            try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: Int.max)
        }
        #expect(try await store.pointSink.ackedSeq(installID: watchInstall) == 0)
    }

    /// A schema 2 context that arrives before its batches: the floor alone, then the next batch follows on.
    @Test func aFloorBeforeAnyBatchLetsTheNextBatchCommit() async throws {
        let store = try PhoneStore.inMemory()
        let receipt = try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 3)
        #expect(receipt == PointSinkReceipt(ackedSeq: 3, floorRaised: true))
        let four = try await store.pointSink.commit(batch(4), origin: watchOrigin(4), endOfStream: true)
        #expect(four.ackedSeq == 4)
        #expect(four.stored > 0)
        #expect(try await store.pointSink.ackedSeq(installID: UUID()) == 0)
    }

    /// Every step `raiseFloor` passes, aborted: after reopening nothing changed, and a retry commits everything.
    @Test(arguments: StoreStep.commitSteps.filter { $0 != .batchChecked })
    func aFloorAbortedAtAnyStepLeavesNothingAndARetryCommitsEverything(step: StoreStep) async throws {
        let db = try TempDatabase()
        do { try await seeded(db.open()) }
        let before = try await counts(db.open())

        let probe = FaultProbe(step)
        do {
            let store = try db.open(fault: probe.hook)
            await #expect(throws: InjectedAbort(step: step)) {
                try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 4)
            }
        }
        #expect(probe.didFire)

        let reopened = try db.open()
        #expect(try await counts(reopened) == before)
        let retry = try await reopened.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 4)
        #expect(retry.floorRaised && retry.ackedSeq == 5 && retry.stored == 6)
        let after = try await counts(db.open())
        #expect(after.acked == 5 && after.held == 1 && after.points == before.points + 6 && after.recorded == 2)
    }

    private struct Counts: Equatable {
        var acked: Int
        var points: Int
        var pending: Int
        var held: Int
        var recorded: Int
        var state: Data?
    }

    private func counts(_ store: PhoneStore) async throws -> Counts {
        Counts(
            acked: try await store.pointSink.ackedSeq(installID: watchInstall), points: try store.rowCount("point"),
            pending: try store.rowCount("pending_upload"), held: try store.rowCount("watch_held"),
            recorded: try store.rowCount("watch_batch"), state: try store.filterStateBytes(watchOrigin(1)))
    }
}

/// DEC-059: a watch point is stored with the watch install it came from, which the upload carries as its `device_id`.
@Suite struct WatchInstallUploadTests {
    @Test func aBatchCarriesEachWatchPointsInstallAndNoneForOtherSources() async throws {
        let store = try PhoneStore.inMemory()
        let other = UUID(uuidString: "0A1B2C3D-4E5F-4061-8273-94A5B6C7D8E9")!
        let phone = track(from: 0, count: 2, source: .phone)
        let first = track(from: 1000, count: 2, startMetres: 300, source: .watch)
        let second = track(from: 2000, count: 2, startMetres: 600, source: .watch)
        _ = try await store.pointSink.commit(phone, origin: .phone, endOfStream: true)
        _ = try await store.pointSink.commit(first, origin: watchOrigin(1), endOfStream: true)
        _ = try await store.pointSink.commit(second, origin: watchOrigin(1, install: other), endOfStream: true)

        let batch = try #require(try await store.formBatch())
        let upload = try await store.batchUpload(batch.id)
        #expect(upload.points == (try await store.batchPoints(batch.id)))
        #expect(upload.points.count == 6)
        for point in upload.points {
            let expected: String? = switch point.source {
            case .watch: first.contains(point) ? watchInstall.uuidString : other.uuidString
            default: nil
            }
            #expect(upload.watchInstalls[point.timestamp] == expected)
        }
    }
}
