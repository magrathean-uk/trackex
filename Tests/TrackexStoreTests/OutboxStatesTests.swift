import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

@Suite struct OutboxStatesTests {
    @Test func quarantineKeepsTheBatchAndItsPointsPendingAndCountsThem() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(track(from: 0, count: 5), origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch(limit: 3))
        try await store.markInFlight(batch.id)
        try await store.quarantine(batch.id, errorCode: "invalid_feature")
        await #expect(throws: StoreError.operationNotAvailable(batch.id)) {
            try await store.quarantine(batch.id, errorCode: "again")
        }

        #expect(try store.rowCount("point") == 5)
        #expect(try await store.pendingPoints().count == 5)
        let op = try #require(try await store.operation(batch.id))
        #expect(op.state == .quarantined)
        #expect(op.errorCode == "invalid_feature")
        #expect(op.pointCount == 3)
        // Quarantined rows stay assigned to their batch, so a new batch takes only the rest.
        let next = try #require(try await store.formBatch())
        #expect(next.pointCount == 2)
        let status = try await store.outboxStatus()
        #expect(status == OutboxStatus(
            pendingPoints: 5, queuedOperations: 1, quarantinedOperations: 1, quarantinedPoints: 3,
            pendingDeletions: 0, lastUploadAt: nil, quarantineReasons: ["invalid_feature"]))
    }

    @Test func pointsHeldByAnAreaDeleteAreCountedApartFromRefusedOnes() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(track(from: 0, count: 5), origin: .phone, endOfStream: true)
        let held = try #require(try await store.formBatch(limit: 3))
        try await store.quarantine(held.id, errorCode: PhoneStore.deletedAreaCode)
        let ticket = try await store.deleteLocally(.day(day2))
        try await store.quarantine(ticket.id.rawValue, errorCode: "invalid_request")
        let before = try await store.outboxStatus()
        #expect(before.quarantinedPoints == 3 && before.deletedAreaPoints == 3)
        #expect(before.quarantinedUndos == 0, "a day delete is no import undo")

        let refused = try #require(try await store.formBatch())
        try await store.quarantine(refused.id, errorCode: "invalid_body")
        let after = try await store.outboxStatus()
        #expect(after.quarantinedPoints == 5 && after.deletedAreaPoints == 3)
        #expect(SendAgainState.result(moved: 1, after: after) == .refusedAgain(points: 2))
    }

    @Test func splittingARefusedBatchRetiresItIntoTwoQueuedHalvesAndStopsAtTheBudget() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(track(from: 0, count: 5), origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)

        #expect(try await store.splitRefusedBatch(batch.id, maxSplits: 2))
        #expect(try await store.operation(batch.id)?.state == .acknowledged)
        #expect(try await store.operation(batch.id)?.pointCount == 0)
        let ops = try await store.operations()
        #expect(ops.map(\.pointCount) == [3, 2])
        #expect(ops.allSatisfy { $0.state == .queued && $0.id > batch.id })
        #expect(try await store.pendingPoints().count == 5)
        #expect(try await store.outboxStatus().lastUploadAt == nil)

        // The budget is shared by the whole tree: the second split is allowed, the third is refused.
        #expect(try await store.splitRefusedBatch(ops[0].id, maxSplits: 2))
        let pieces = try await store.operations()
        #expect(pieces.map(\.pointCount) == [2, 2, 1])
        #expect(try await store.splitRefusedBatch(pieces[0].id, maxSplits: 2) == false)
        #expect(try await store.pendingPoints().count == 5)
    }

    @Test func splitHalvesKeepTheirParentsPlaceAheadOfADeleteQueuedAfterIt() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(track(from: 0, count: 4), origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        let ticket = try await store.deleteLocally(.day(day2))
        #expect(try await store.splitRefusedBatch(batch.id))
        let halves = try await store.operations().filter { $0.kind == .batch }
        #expect(try await store.splitRefusedBatch(halves[0].id))
        let order = try await store.operations()
        #expect(order.map(\.kind) == [.batch, .batch, .batch, .delete(.day(day2))], "every piece runs before the delete")
        #expect(order.last?.id == ticket.id.rawValue)
        #expect(order.dropLast().map(\.pointCount).reduce(0, +) == 4)
        #expect(try await store.pendingDeletes().map(\.id) == [ticket.id.rawValue])
    }

    @Test func aPieceADeletionPrunedNeverRefundsTheSplitBudget() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(track(from: 0, count: 2), origin: .phone, endOfStream: true)
        _ = try await store.pointSink.commit(track(from: 86_400, count: 2, startMetres: 2000), origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        #expect(try await store.splitRefusedBatch(batch.id, maxSplits: 1))
        // The day 2 half is emptied and pruned while queued; the one split made stays spent.
        _ = try await store.deleteLocally(.day(day2))
        let pieces = try await store.operations().filter { $0.kind == .batch }
        #expect(pieces.map(\.pointCount) == [2])
        #expect(try await store.splitRefusedBatch(pieces[0].id, maxSplits: 1) == false)
    }

    @Test func requeueingLeavesAQuarantinedDeleteHeldWithItsReason() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(track(from: 0, count: 1), origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.quarantine(batch.id, errorCode: "invalid_body")
        let ticket = try await store.deleteLocally(.day(day2))
        try await store.quarantine(ticket.id.rawValue, errorCode: "invalid_request")
        #expect(try await store.requeueQuarantined() == 1)
        let delete = try #require(try await store.operation(ticket.id.rawValue))
        #expect(delete.state == .quarantined)
        #expect(delete.errorCode == "invalid_request")
        #expect(try await store.outboxStatus().quarantineReasons == ["invalid_request"])
    }

    @Test func aSinglePointAndADeleteCannotBeSplit() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(track(from: 0, count: 1), origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        #expect(try await store.splitRefusedBatch(batch.id) == false)
        #expect(try await store.splitRefusedBatch(9_999) == false)
        let ticket = try await store.deleteLocally(.day(day1))
        #expect(try await store.splitRefusedBatch(ticket.id.rawValue) == false)
    }

    @Test func requeueingMovesEveryQuarantinedOperationBackToQueuedInOrderAndClearsTheirCode() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(track(from: 0, count: 4), origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch(limit: 2))
        try await store.markInFlight(batch.id)
        try await store.quarantine(batch.id, errorCode: "invalid_body")
        let other = try #require(try await store.formBatch())
        #expect(try await store.requeueQuarantined() == 1)
        #expect(try await store.requeueQuarantined() == 0)

        // The requeued batch is a new operation in its old place, so a settling completion for the old
        // id is never taken for it.
        let ops = try await store.operations()
        #expect(ops.count == 2)
        #expect(ops[0].id != batch.id && ops[0].pointCount == 2)
        #expect(ops[1].id == other.id)
        #expect(ops.allSatisfy { $0.state == .queued && $0.errorCode == nil })
        #expect(try await store.operation(batch.id)?.state == .acknowledged)
        let status = try await store.outboxStatus()
        #expect(status.quarantinedOperations == 0)
        #expect(status.quarantineReasons.isEmpty)
    }

    @Test func deleteAcknowledgementRecordsTheHubCountAndTime() async throws {
        let clock = TestClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        _ = try await store.pointSink.commit(track(from: 0, count: 2), origin: .phone, endOfStream: true)
        let ticket = try await store.deleteLocally(.day(day1))
        #expect(try await store.pendingDeletes().map(\.id) == [ticket.id.rawValue])
        #expect(try await store.outboxStatus().pendingDeletions == 1)
        await #expect(throws: StoreError.operationNotAvailable(ticket.id.rawValue)) {
            try await store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 2)
        }
        try await store.markInFlight(ticket.id.rawValue)
        clock.set(clock.now.addingTimeInterval(60))
        try await store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 7)

        let op = try #require(try await store.operation(ticket.id.rawValue))
        #expect(op.state == .acknowledged)
        #expect(op.hubDeleted == 7)
        #expect(op.localDeleted == 2)
        #expect(try await store.pendingDeletes().isEmpty)
        let status = try await store.outboxStatus()
        #expect(status.pendingDeletions == 0)
        #expect(status.queuedOperations == 0)
        // A deletion's acknowledgement never reads as a point upload (#287).
        #expect(status.lastUploadAt == nil)
        #expect(status.lastDeletionAcknowledgedAt == clock.now)
        #expect(status.lastAcknowledgementAt == clock.now)
    }

    @Test func aBatchAcknowledgementMovesTheUploadTimeAndALaterDeletionOnlyTheAcknowledgement() async throws {
        let clock = TestClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        _ = try await store.pointSink.commit(track(from: 0, count: 2), origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        try await store.acknowledgeBatch(batch.id)
        let uploaded = clock.now
        clock.set(uploaded.addingTimeInterval(120))
        let ticket = try await store.deleteLocally(.day(day1))
        try await store.markInFlight(ticket.id.rawValue)
        try await store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 1)
        let status = try await store.outboxStatus()
        #expect(status.lastUploadAt == uploaded)
        #expect(status.lastDeletionAcknowledgedAt == clock.now)
        #expect(status.lastAcknowledgementAt == clock.now)
    }

    @Test func anEmptyBatchIsAcknowledgedLocallyOnlyWhenItHoldsNoPoint() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(track(from: 0, count: 3), origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        await #expect(throws: StoreError.operationNotAvailable(batch.id)) { try await store.acknowledgeEmptyBatch(batch.id) }
        _ = try await store.deleteLocally(.day(day1))
        #expect(try await store.operation(batch.id)?.pointCount == 0)
        try await store.acknowledgeEmptyBatch(batch.id)
        #expect(try await store.operation(batch.id)?.state == .acknowledged)
        #expect(try await store.outboxStatus().lastUploadAt == nil)
        #expect(try await store.operation(9_999) == nil)
    }

    /// An upload that ended while the phone's date was a week ahead holds a delete for one landing window at most.
    @Test func aLandingDeadlineFromAClockThatWasAheadIsLowered() async throws {
        let clock = TestClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        let today = clock.now
        _ = try await store.pointSink.commit(track(from: 0, count: 2), origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        clock.set(today.addingTimeInterval(7 * 86_400))
        _ = try store.withCurrentBatch(batch.id) { $0 }
        try await store.releaseHandoff(batch.id)
        clock.set(today)
        let delete = try await store.deleteLocally(.day(day1)).id.rawValue
        try await store.acknowledgeEmptyBatch(batch.id)

        #expect(try await store.landingDeadline(beforeDelete: delete) == today.addingTimeInterval(PhoneStore.landingWindow))
        clock.set(today.addingTimeInterval(60))
        #expect(try await store.landingDeadline(beforeDelete: delete) == today.addingTimeInterval(PhoneStore.landingWindow),
                "the lowered deadline is stored and does not move")
        clock.set(today.addingTimeInterval(PhoneStore.landingWindow))
        #expect(try await store.landingDeadline(beforeDelete: delete) == nil)
        try await store.markInFlight(delete)
        #expect(try await store.acknowledgeDelete(delete, hubDeleted: 0) == nil)
    }
}
