import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// Sample data (item 12G) pauses the outbox: no flush, background wake or "Send again" reaches the hub while
/// it is on, and the queue is sent as usual once it is off.
@Suite(.stopsUploadRigs) struct OutboxPausedTests {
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

    /// #100: "Send again" while paused leaves a held batch held and sends nothing; once resumed it moves it.
    @Test func sendAgainLeavesAHeldBatchAloneWhilePaused() async throws {
        let paused = Mutex(false)
        let rig = try OutboxRig(paused: { paused.withLock { $0 } })
        let track = outboxTrack(from: 0, count: 1)
        try await rig.commit(track)
        await rig.hub.refuse(track)
        await rig.outbox.flush()
        #expect(try await rig.outbox.status().quarantinedOperations == 1)
        let calls = await rig.hub.calls.count

        paused.withLock { $0 = true }
        #expect(try await rig.outbox.sendQuarantinedAgain() == 0)
        #expect(try await rig.outbox.status().quarantinedOperations == 1, "the held batch stays held")
        #expect(await rig.hub.calls.count == calls)

        paused.withLock { $0 = false }
        #expect(try await rig.outbox.sendQuarantinedAgain() == 1)
    }

    /// #100: a system wake for the upload session while paused completes at once and sends nothing.
    @Test func aMatchingSystemWakeCompletesWithoutSendingWhilePaused() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin, paused: { true })
        try await rig.commit(outboxTrack(from: 0, count: 2))
        let completions = Mutex(0)
        let handled = await rig.outbox.handleBackgroundSessionEvents(identifier: uploadIdentifier) {
            completions.withLock { $0 += 1 }
        }
        #expect(handled)
        #expect(completions.withLock { $0 } == 1, "completed before returning, not held for a session event")
        #expect(stub.requests.isEmpty)
        #expect(await rig.hub.calls.isEmpty)
        #expect(try await rig.store.pendingPoints().count == 2)
        #expect(try await rig.outbox.status().queuedOperations == 0, "no batch was formed")
    }
}
