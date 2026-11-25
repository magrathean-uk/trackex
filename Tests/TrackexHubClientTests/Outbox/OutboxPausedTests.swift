import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// Sample data (item 12G) pauses the outbox: no flush, background wake or "Send again" reaches the hub while
/// it is on, and the queue is sent as usual once it is off.
@Suite struct OutboxPausedTests {
    @Test func nothingIsSentWhilePausedAndTheQueueGoesOnceResumed() async throws {
        let paused = Mutex(true)
        let rig = try OutboxRig(paused: { paused.withLock { $0 } })
        try await rig.commit(outboxTrack(from: 0, count: 3))

        await rig.outbox.flush()
        await rig.outbox.flush(trigger: .relaunch)
        #expect(try await rig.outbox.sendQuarantinedAgain() == 0)
        #expect(await rig.hub.calls.isEmpty)
        #expect(try await rig.store.pendingPoints().count == 3)

        paused.withLock { $0 = false }
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.calls == [.ingest(3)])
        #expect(try await rig.store.pendingPoints().isEmpty)
    }
}
