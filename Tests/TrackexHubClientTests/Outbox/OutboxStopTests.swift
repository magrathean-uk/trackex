import Foundation
import Synchronization
import Testing
@testable import TrackexHubClient

@Suite(.stopsUploadRigs) struct OutboxStopTests {
    @Test func outboxCancelsAnInProcessSendAndWaitsForItToReturn() async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 1))
        await rig.hub.hold()
        await rig.hub.script(.waitForCancellation)
        let flush = Task { await rig.outbox.flush() }
        await rig.hub.waitUntilHeld()

        let returned = Mutex(false)
        let stop = Task {
            await rig.outbox.stop()
            returned.withLock { $0 = true }
        }
        try await eventually("the stop began while the hub was still holding the send") { await rig.outbox.stopped }
        #expect(!returned.withLock { $0 }, "stop must wait while the send unwinds")
        await rig.hub.release()

        try await eventually("the cancelled send unwound") { returned.withLock { $0 } }
        try #require(returned.withLock { $0 })
        await stop.value
        await flush.value
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(1)])
        #expect(await rig.hub.stored.isEmpty)
        #expect(try await rig.outbox.status().pendingPoints == 1)
    }

    @Test func uploaderCancelsTheSessionAndWaitsForTaskCleanup() async throws {
        let certificate = try StubCertificate.hub.get()
        let reply = DispatchSemaphore(value: 0)
        defer { reply.signal() }
        let stub = try await TLSStub(certificate: certificate) { _ in
            reply.wait()
            return .json(200, okReply)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 1))
        await rig.outbox.flush()
        try await eventually("the upload reached the hub") { stub.requests.count == 1 }
        try #require(stub.requests.count == 1)
        #expect(rig.leftoverBodies.count == 1)

        await rig.uploader.stop()

        #expect(rig.leftoverBodies.isEmpty, "the cancelled task's delegate removed its body before stop returned")
        #expect(rig.log.names.contains("task_completed"))
        #expect(try await rig.outbox.status().pendingPoints == 1, "the cancelled task is still pending")
    }
}
