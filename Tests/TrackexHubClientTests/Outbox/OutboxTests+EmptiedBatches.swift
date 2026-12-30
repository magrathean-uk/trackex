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
}
