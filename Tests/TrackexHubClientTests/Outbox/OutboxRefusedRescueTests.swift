import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// A refused rescue does not settle what the original task will do: the delete behind it waits for that task.
extension OutboxStaleRescueTests {
    @Test(arguments: [HubError.rejected(status: 422, code: "invalid_feature", message: ""),
                      HubError.rejected(status: 403, code: "forbidden", message: "")])
    func aRefusedRescueHoldsTheDeleteUntilTheOriginalTaskThatLandsAfterItReports(error: HubError) async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let landed = Mutex(false)
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            landed.withLock { $0 = true }
            return .json(200, okReply)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 3))

        await rig.outbox.flush()
        try await eventually("the upload reached the hub") { stub.requests.count == 1 }
        let deletions = OutboxDeletionCoordinator(store: rig.store, outbox: rig.outbox, flushOnDelete: false)
        _ = try await deletions.delete(.day(outboxDay1))
        await rig.hub.script(.fail(error))
        rig.clock.advance(StoreOutbox.staleUploadAge + 1)
        await rig.outbox.flush()

        try #require(await rig.hub.calls == [.ingest(3)], "the delete waits for the original task")
        #expect(await rig.uploader.isUploading(1), "the task is left to report")
        #expect(try await rig.store.operation(1)?.state == .inFlight)
        #expect(await rig.outbox.nextRetry == nil)
        rig.clock.advance(StoreOutbox.staleUploadAge + 1)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(3)], "no second rescue while the task is out")

        // The original task commits at the hub after the rescue was refused.
        await rig.hub.hold()
        gate.signal()
        await rig.hub.waitUntilHeld()
        #expect(landed.withLock { $0 }, "the task landed before the hub delete, so the delete covers its points")
        #expect(await rig.hub.calls == [.ingest(3), .deleteDay(outboxDay1)])
        await rig.hub.release()
        try await eventually("the delete completed") { try await deletions.pending().isEmpty }
        #expect(try await rig.store.operation(1)?.state == .acknowledged)
        #expect(try await rig.outbox.status().quarantinedOperations == 0)
    }

    @Test func aRefusedRescueWhoseTaskThenFailsTakesTheRefusalAndReleasesTheDelete() async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            return .json(500, #"{"error":{"code":"internal","message":"later"}}"#)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 3))

        await rig.outbox.flush()
        try await eventually("the upload reached the hub") { stub.requests.count == 1 }
        let deletions = OutboxDeletionCoordinator(store: rig.store, outbox: rig.outbox, flushOnDelete: false)
        _ = try await deletions.delete(.day(outboxDay1))
        await rig.hub.script(.fail(.rejected(status: 422, code: "invalid_feature", message: "")))
        rig.clock.advance(StoreOutbox.staleUploadAge + 1)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(3)])

        gate.signal()
        // The hub refused the whole body and the task did not land; a deletion emptied the batch, so it is retired.
        try await eventually("the delete was released") { try await deletions.pending().isEmpty }
        #expect(await rig.hub.calls == [.ingest(3), .deleteDay(outboxDay1)])
        #expect(try await rig.store.operation(1)?.state == .acknowledged)
        #expect(try await rig.outbox.status().quarantinedOperations == 0)
        #expect(await rig.outbox.nextRetry == nil)
    }

    @Test func aRefusedRescueWhoseTaskEndsWithNoReplyHoldsTheDeleteUntilARelaunchFindsTheTaskGone() async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            return .dropped
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 3))

        await rig.outbox.flush()
        try await eventually("the upload reached the hub") { stub.requests.count == 1 }
        let deletions = OutboxDeletionCoordinator(store: rig.store, outbox: rig.outbox, flushOnDelete: false)
        _ = try await deletions.delete(.day(outboxDay1))
        await rig.hub.script(.fail(.rejected(status: 422, code: "invalid_feature", message: "")))
        rig.clock.advance(StoreOutbox.staleUploadAge + 1)
        await rig.outbox.flush()
        try #require(await rig.hub.calls == [.ingest(3)])

        // The task's connection fails before any reply: the hub may still finish that request.
        gate.signal()
        try await eventually("the task ended with no reply") {
            rig.log.events.contains { $0.fields["reason"] == .string("transport") }
        }
        try await eventually("its completion was settled") { await !rig.uploader.isUploading(1) }
        await rig.outbox.flush(trigger: .backgroundSession)
        rig.clock.advance(StoreOutbox.staleUploadAge + 1)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(3)], "a transport failure releases nothing")
        #expect(try await rig.store.operation(1)?.state == .inFlight)
        #expect(try await deletions.pending().count == 1)

        // A relaunch: a new outbox over the same store finds no task for the batch, so the refusal stands.
        let relaunched = StoreOutbox(
            store: rig.store, hub: rig.hub, deviceID: outboxDeviceID, backoff: OutboxBackoff(initial: 5, maximum: 600),
            now: rig.clock.function, sleep: rig.retries.sleep, fault: nil, uploader: rig.uploader, diagnostics: rig.log)
        UploadRigRegistry.stopAtTeardown(relaunched)
        await relaunched.flush(trigger: .relaunch)
        // The task that ended with no reply may still land (#91): the delete is sent once it cannot.
        try await eventually("the refused batch settled") { try await rig.store.operation(1)?.state == .acknowledged }
        #expect(await rig.hub.calls == [.ingest(3)])
        #expect(try await deletions.pending().count == 1)
        rig.clock.advance(PhoneStore.landingWindow)
        await relaunched.flush()
        #expect(try await deletions.pending().isEmpty)
        #expect(await rig.hub.calls == [.ingest(3), .deleteDay(outboxDay1)])
        #expect(stub.requests.count == 1)
    }
}
