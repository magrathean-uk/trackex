import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

@Suite("Outbox background uploads: the in-process rescue of a stale task", .serialized)
struct OutboxStaleRescueTests {
    @Test func theStaleAgeIsShortEnoughForADeferredCellularTaskToBeRescuedPromptly() {
        #expect(StoreOutbox.staleUploadAge <= 30, "the 19 Nov walk lost about 2 minutes per batch at 120 s")
    }

    @Test func aStaleBackgroundTaskIsSentInProcessAcknowledgedAndThenCancelled() async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            return .json(200, okReply)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 2))

        await rig.outbox.flush()
        try await eventually("the upload reached the hub") { stub.requests.count == 1 }
        rig.clock.advance(StoreOutbox.staleUploadAge - 1)
        await rig.outbox.flush()
        #expect(await rig.hub.calls.isEmpty, "a task younger than the limit is left alone")

        rig.clock.advance(2)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(2)])
        #expect(try await rig.store.pendingPoints().isEmpty)
        #expect(try await rig.store.operation(1)?.state == .acknowledged)
        #expect(rig.log.names.contains("stale_upload"))
        try await eventually("the stale task was cancelled") { await !rig.uploader.isUploading(1) }
        #expect(await rig.outbox.nextRetry == nil, "the cancelled task's completion is not a failure")
        try await eventually("the cancelled task reported back") {
            let names = rig.log.names
            guard let acknowledged = names.firstIndex(of: "acknowledged"), let last = names.lastIndex(of: "task_completed")
            else { return false }
            return acknowledged < last
        }
    }

    @Test func aFailedInProcessAttemptLeavesTheTaskAndTheBatchAndIsRepeatedNoSoonerThanTheStaleAge() async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            return .json(200, okReply)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 2))

        await rig.outbox.flush()
        try await eventually("the upload reached the hub") { stub.requests.count == 1 }
        await rig.hub.script(.fail(.unreachable))
        rig.clock.advance(StoreOutbox.staleUploadAge + 1)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(2)])
        #expect(await rig.outbox.nextRetry == nil, "the batch waits for its task, it does not back off")
        #expect(await rig.uploader.isUploading(1), "the background task is kept")
        #expect(try await rig.store.operation(1)?.state == .inFlight)

        rig.clock.advance(StoreOutbox.staleUploadAge - 1)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(2)], "no second attempt sooner than the stale age")

        rig.clock.advance(2)
        await rig.hub.script(.fail(.server(status: 503, code: "busy")))
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(2), .ingest(2)], "one more attempt after the stale age")
        #expect(await rig.uploader.isUploading(1))
        #expect(try await rig.store.operation(1)?.state == .inFlight)

        gate.signal()
        try await eventually("the background task delivered") { try await rig.store.pendingPoints().isEmpty }
        #expect(stub.requests.count == 1)
    }

    @Test func aStaleTaskIsRescuedAtItsDeadlineWithoutAnotherFlush() async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            return .json(200, okReply)
        }
        let sleeper = DeadlineSleeper()
        let rig = try UploadRig(stub, pin: certificate.pin, deadlineSleep: sleeper.sleep)
        try await rig.commit(outboxTrack(from: 0, count: 2))

        await rig.outbox.flush()
        try await eventually("the upload reached the hub") { stub.requests.count == 1 }
        try await eventually("one check at the task's stale age") { sleeper.requested == [StoreOutbox.staleUploadAge + 1] }
        await rig.outbox.flush(trigger: .relaunch)
        #expect(sleeper.requested.count == 1, "checks are coalesced")

        rig.clock.advance(StoreOutbox.staleUploadAge + 1)
        sleeper.fire()
        try await eventually("rescued in process") { try await rig.store.operation(1)?.state == .acknowledged }
        #expect(await rig.hub.calls == [.ingest(2)])
        #expect(rig.log.names.contains("stale_upload"))
    }

    @Test func aStaleRescueSendsTheExactSubmittedBodyBeforeAFollowingDelete() async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            return .json(200, okReply)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 3) + outboxTrack(from: 86_400, count: 2))

        await rig.outbox.flush()
        try await eventually("the upload reached the hub") { stub.requests.count == 1 }
        let deletions = OutboxDeletionCoordinator(store: rig.store, outbox: rig.outbox, flushOnDelete: false)
        _ = try await deletions.delete(.day(outboxDay1))
        #expect(try await rig.store.batchPoints(1).count == 2, "the deletion removed three of the batch's points")

        rig.clock.advance(StoreOutbox.staleUploadAge + 1)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(5), .deleteDay(outboxDay1)], "the whole submitted body, then the delete")
        #expect(await rig.hub.stored.count == 2, "the hub delete covers every point the stale task could deliver")
        #expect(try await rig.store.operation(1)?.state == .acknowledged)
        #expect(try await deletions.pending().isEmpty)
    }

    @Test func aStaleTaskOfABatchADeletionEmptiedNoLongerBlocksTheQueue() async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            return .json(200, okReply)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 3))

        await rig.outbox.flush()
        try await eventually("the upload reached the hub") { stub.requests.count == 1 }
        let deletions = OutboxDeletionCoordinator(store: rig.store, outbox: rig.outbox, flushOnDelete: false)
        _ = try await deletions.delete(.day(outboxDay1))
        #expect(try await rig.store.batchPoints(1).isEmpty)

        rig.clock.advance(StoreOutbox.staleUploadAge + 1)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(3), .deleteDay(outboxDay1)])
        #expect(try await rig.store.operation(1)?.state == .acknowledged)
        #expect(try await deletions.pending().isEmpty)
    }

    @Test func aStaleTaskWhoseBodyIsGoneIsLeftWaitingWithAQueuedDeleteBehindIt() async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            return .json(200, okReply)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 3))

        await rig.outbox.flush()
        try await eventually("the upload reached the hub") { stub.requests.count == 1 }
        let deletions = OutboxDeletionCoordinator(store: rig.store, outbox: rig.outbox, flushOnDelete: false)
        _ = try await deletions.delete(.day(outboxDay1))
        for name in rig.leftoverBodies { try FileManager.default.removeItem(at: rig.bodies.appendingPathComponent(name)) }

        rig.clock.advance(StoreOutbox.staleUploadAge + 1)
        await rig.outbox.flush()
        #expect(await rig.hub.calls.isEmpty, "no rescue, and the delete waits behind the batch")
        #expect(await rig.uploader.isUploading(1), "the task is not cancelled")
        #expect(try await rig.store.operation(1)?.state == .inFlight)
        #expect(await rig.outbox.nextRetry == nil)
        #expect(!rig.log.names.contains("stale_upload"))

        gate.signal()
        try await eventually("the task's own completion released the delete") {
            let acknowledged = try await rig.store.operation(1)?.state == .acknowledged
            let calls = await rig.hub.calls
            return acknowledged && calls == [.deleteDay(outboxDay1)]
        }
    }

    @Test(arguments: [HubError.rejected(status: 429, code: "busy", message: ""), HubError.server(status: 500, code: "internal")])
    func aRescueThatFailsForNowLeavesTheTaskAndTheBatchInFlightAndAQueuedDeleteBehindIt(error: HubError) async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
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

        #expect(await rig.hub.calls == [.ingest(3)], "the delete stays behind the batch")
        #expect(try await rig.outbox.status().quarantinedOperations == 0)
        #expect(await rig.uploader.isUploading(1), "the task is not cancelled")
        #expect(try await rig.store.operation(1)?.state == .inFlight)
        #expect(await rig.outbox.nextRetry == nil)
        #expect(!rig.log.names.contains("quarantined"))

        gate.signal()
        try await eventually("the task's own completion settled the batch and released the delete") {
            let acknowledged = try await rig.store.operation(1)?.state == .acknowledged
            let calls = await rig.hub.calls
            return acknowledged && calls == [.ingest(3), .deleteDay(outboxDay1)]
        }
    }

    @Test(arguments: [HubError.rejected(status: 422, code: "invalid_feature", message: ""),
                      HubError.rejected(status: 403, code: "forbidden", message: "")])
    func aRefusedRescueOfABatchADeletionEmptiedCancelsTheTaskAndReleasesTheDelete(error: HubError) async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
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

        // The hub refused the whole body, so the task carries nothing it would accept; nothing is left to hold.
        #expect(await rig.hub.calls == [.ingest(3), .deleteDay(outboxDay1)])
        #expect(try await rig.store.operation(1)?.state == .acknowledged)
        #expect(try await rig.outbox.status().quarantinedOperations == 0)
        try await eventually("the refused task was cancelled") { await !rig.uploader.isUploading(1) }
        #expect(await rig.outbox.nextRetry == nil)
    }

    @Test func aRefusedRescueGoesThroughTheSplitAndItsBudgetInsteadOfRepeating() async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<16 { gate.signal() } }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            return .json(200, okReply)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 4))
        await rig.hub.refuseEverything()

        await rig.outbox.flush()
        try await eventually("the upload reached the hub") { stub.requests.count == 1 }
        for _ in 0..<12 {
            rig.clock.advance(StoreOutbox.staleUploadAge + 1)
            await rig.outbox.flush()
        }
        // 4 points: three splits, then four single points; each piece is rescued once and refused.
        #expect(await rig.hub.ingestCalls == 7)
        let status = try await rig.outbox.status()
        #expect(status.quarantinedPoints == 4)
        #expect(status.queuedOperations == 0)
        #expect(rig.log.names.filter { $0 == "batch_split" }.count == 3)
    }
}
