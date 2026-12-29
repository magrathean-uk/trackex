import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// A batch a deletion has emptied is never uploaded (#287).
extension OutboxTests {
    @Test func aQueuedBatchADeletionEmptiesIsDroppedWithoutAnUpload() async throws {
        try await withRigBox { box in
            let rig = try OutboxRig { step in
                guard case .batchFormed = step, let rig = box.rig else { return }
                _ = try await rig.coordinator().delete(.day(outboxDay1))
            }
            box.rig = rig
            try await rig.commit(outboxTrack(from: 0, count: 3))
            await rig.outbox.flush()

            #expect(await rig.hub.calls == [.deleteDay(outboxDay1)], "no ingest for the emptied batch")
            // Only a deletion was acknowledged: it never reads as a point upload (#287).
            #expect(try await rig.outbox.status() == OutboxStatus(lastDeletionAcknowledgedAt: rig.clock.now))
        }
    }

    @Test func anInFlightBatchADeletionEmptiesIsAcknowledgedLocallyWithoutAnUpload() async throws {
        try await withRigBox { box in
            let rig = try OutboxRig { step in
                guard case .inFlight(let id) = step, let rig = box.rig,
                      try await rig.store.operation(id)?.kind == .batch else { return }
                _ = try await rig.coordinator().delete(.day(outboxDay1))
            }
            box.rig = rig
            try await rig.commit(outboxTrack(from: 0, count: 3))
            let batch = try #require(try await rig.store.formBatch())
            await rig.outbox.flush()

            #expect(await rig.hub.calls == [.deleteDay(outboxDay1)], "no ingest for the emptied batch")
            let op = try #require(try await rig.store.operation(batch.id))
            #expect(op.state == .acknowledged)
            #expect(op.pointCount == 0)
            #expect(try await rig.outbox.status().queuedOperations == 0)
        }
    }

    @Test func anInFlightBatchEmptiedAfterAFailedSendIsAcknowledgedLocallyOnTheRetry() async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 3))
        await rig.hub.script(.fail(.unreachable))
        await rig.outbox.flush()
        let batch = try #require(try await rig.store.operations().first)
        #expect(batch.state == .inFlight)
        _ = try await rig.coordinator().delete(.day(outboxDay1))

        // The failed send may still land, so the delete waits out the batch's landing window (round 3).
        rig.clock.advance(5)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(3)])
        rig.clock.advance(PhoneStore.landingWindow)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(3), .deleteDay(outboxDay1)])
        #expect(try await rig.store.operation(batch.id)?.state == .acknowledged)
    }
}
