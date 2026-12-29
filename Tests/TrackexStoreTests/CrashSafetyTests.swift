import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// Aborts the point commit, the held Watch batch and the local deletion at every step, reopens the database and checks
/// that either all of the transaction's rows exist or none do. `AbortedTransactionTests` does the same for the import
/// undo, the repeat of deletions after a hub restore, the split of a refused batch and Send again.
@Suite struct CrashSafetyTests {
    private struct Snapshot: Equatable {
        var pending: [Point]
        var ackedSeq: Int
        var points: Int
        var markers: Int
        var recordedBatches: Int
        var heldBatches: Int
        var filterState: Data?
        var operations: Int
        var tombstones: Int

        init(_ store: PhoneStore) async throws {
            pending = try await store.pendingPoints()
            ackedSeq = try await store.pointSink.ackedSeq(installID: watchInstall)
            points = try store.rowCount("point")
            markers = try store.rowCount("marker")
            recordedBatches = try store.rowCount("watch_batch")
            heldBatches = try store.rowCount("watch_held")
            filterState = try store.filterStateBytes(watchOrigin(1))
            operations = try store.rowCount("outbox_operation")
            tombstones = try store.rowCount("tombstone")
        }
    }

    private func batch(_ seq: Int) -> [Point] {
        var points = track(from: Double(seq) * 100, count: 4, startMetres: Double(seq) * 100, source: .watch)
        points[1].event = .arrived
        return points
    }

    @Test(arguments: StoreStep.commitSteps)
    func watchCommitAbortedAtAnyStepLeavesNothingAndARetryCommitsEverything(step: StoreStep) async throws {
        let db = try TempDatabase()
        do {
            let store = try db.open()
            #expect(try await store.pointSink.commit(batch(1), origin: watchOrigin(1), endOfStream: false).ackedSeq == 1)
        }
        let before = try await Snapshot(db.open())

        let probe = FaultProbe(step)
        do {
            let store = try db.open(fault: probe.hook)
            await #expect(throws: InjectedAbort(step: step)) {
                try await store.pointSink.commit(batch(2), origin: watchOrigin(2), endOfStream: false)
            }
        }
        #expect(probe.didFire)

        let reopened = try db.open()
        #expect(try await Snapshot(reopened) == before)
        let retry = try await reopened.pointSink.commit(batch(2), origin: watchOrigin(2), endOfStream: false)
        #expect(retry.ackedSeq == 2)
        #expect(retry.stored == 4)
        let after = try await Snapshot(db.open())
        #expect(after.ackedSeq == 2)
        #expect(after.pending.count == before.pending.count + 4)
        #expect(after.markers == before.markers + 1)
        #expect(after.filterState != before.filterState)
    }

    /// The commit that closes a gap also commits the held batch; aborted at any step, the held batch
    /// stays held and nothing of either batch is stored.
    @Test(arguments: StoreStep.commitSteps)
    func gapClosingCommitAbortedAtAnyStepKeepsTheHeldBatch(step: StoreStep) async throws {
        let db = try TempDatabase()
        do {
            let store = try db.open()
            #expect(try await store.pointSink.commit(batch(1), origin: watchOrigin(1), endOfStream: false).ackedSeq == 1)
            #expect(try await store.pointSink.commit(batch(3), origin: watchOrigin(3), endOfStream: false).ackedSeq == 1)
        }
        let before = try await Snapshot(db.open())
        #expect(before.heldBatches == 1)

        let probe = FaultProbe(step)
        do {
            let store = try db.open(fault: probe.hook)
            await #expect(throws: InjectedAbort(step: step)) {
                try await store.pointSink.commit(batch(2), origin: watchOrigin(2), endOfStream: false)
            }
        }
        #expect(probe.didFire)

        let reopened = try db.open()
        #expect(try await Snapshot(reopened) == before)
        let retry = try await reopened.pointSink.commit(batch(2), origin: watchOrigin(2), endOfStream: false)
        #expect(retry.ackedSeq == 3)
        #expect(retry.stored == 8)
        let after = try await Snapshot(db.open())
        #expect(after.heldBatches == 0)
        #expect(after.pending.count == before.pending.count + 8)
    }

    /// New fixes under a number the phone has committed (`commitReused`) are written in one transaction too; that number
    /// is recorded already and the acknowledgement does not move.
    @Test(arguments: StoreStep.commitSteps.filter { $0 != .batchRecorded && $0 != .ackedSeqWritten })
    func aReusedNumberAbortedAtAnyStepLeavesNothingAndARetryStoresTheNewFixes(step: StoreStep) async throws {
        let db = try TempDatabase()
        do {
            let store = try db.open()
            #expect(try await store.pointSink.commit(batch(1), origin: watchOrigin(1), endOfStream: false).ackedSeq == 1)
        }
        let before = try await Snapshot(db.open())

        let probe = FaultProbe(step)
        do {
            let store = try db.open(fault: probe.hook)
            await #expect(throws: InjectedAbort(step: step)) {
                try await store.pointSink.commit(batch(2), origin: watchOrigin(1), endOfStream: false)
            }
        }
        #expect(probe.didFire)

        let reopened = try db.open()
        #expect(try await Snapshot(reopened) == before)
        let retry = try await reopened.pointSink.commit(batch(2), origin: watchOrigin(1), endOfStream: false)
        #expect(retry.ackedSeq == 1 && retry.stored == 4 && !retry.repeatedBatch)
        let again = try await reopened.pointSink.commit(batch(2), origin: watchOrigin(1), endOfStream: false)
        #expect(again == PointSinkReceipt(ackedSeq: 1, repeatedBatch: true))
        let after = try await Snapshot(db.open())
        #expect(after.pending.count == before.pending.count + 4)
        #expect(after.recordedBatches == before.recordedBatches)
    }

    @Test func holdingABatchAbortedLeavesNothingHeld() async throws {
        let db = try TempDatabase()
        let probe = FaultProbe(.batchHeld)
        do {
            let store = try db.open(fault: probe.hook)
            await #expect(throws: InjectedAbort(step: .batchHeld)) {
                try await store.pointSink.commit(batch(2), origin: watchOrigin(2), endOfStream: false)
            }
        }
        #expect(probe.didFire)
        let reopened = try db.open()
        #expect(try reopened.rowCount("watch_held") == 0)
        #expect(try await reopened.pointSink.commit(batch(2), origin: watchOrigin(2), endOfStream: false) == PointSinkReceipt(ackedSeq: 0))
    }

    @Test(arguments: StoreStep.deletionSteps)
    func deletionAbortedAtAnyStepLeavesEverythingInPlace(step: StoreStep) async throws {
        let db = try TempDatabase()
        do {
            let store = try db.open()
            _ = try await store.pointSink.commit(batch(1), origin: watchOrigin(1), endOfStream: true)
            _ = try await store.formBatch(limit: 2)
        }
        let before = try await Snapshot(db.open())
        #expect(before.pending.count == 4)

        let probe = FaultProbe(step)
        do {
            let store = try db.open(fault: probe.hook)
            await #expect(throws: InjectedAbort(step: step)) { try await store.deleteLocally(.day(day1)) }
        }
        #expect(probe.didFire)

        let reopened = try db.open()
        #expect(try await Snapshot(reopened) == before)
        let ticket = try await reopened.deleteLocally(.day(day1))
        #expect(ticket.localDeleted == 4)
        let after = try await Snapshot(db.open())
        #expect(after.pending.isEmpty)
        #expect(after.tombstones == 1)
        #expect(after.operations == 1)
    }
}
