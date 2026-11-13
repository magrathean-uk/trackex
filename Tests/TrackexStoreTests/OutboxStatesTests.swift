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
            pendingDeletions: 0, lastUploadAt: nil))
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
        #expect(status.lastUploadAt == clock.now)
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
}
