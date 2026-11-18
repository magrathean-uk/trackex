import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

@Suite("Outbox background uploads: busy replies, unverified replies and stale tasks", .serialized)
struct OutboxBackgroundRetryTests {
    @Test(arguments: [408, 425, 429])
    func aBusyReplyBacksOffInsteadOfQuarantining(status: Int) async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in
            .json(status, #"{"error":{"code":"busy","message":"later"}}"#)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 2))

        await rig.outbox.flush()
        try await eventually("backing off") { await rig.outbox.nextRetry != nil }
        #expect(try await rig.outbox.status().quarantinedOperations == 0)
        #expect(rig.log.events.contains { $0.fields["reason"] == .string("busy") })
        #expect(try await rig.store.operations().first?.state == .inFlight)
    }

    @Test func backToBackUploadsAreEachSentOnceEvenOverAKeptAliveConnection() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate, keepAlive: true) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: Contract.maxOverlandFeatures + 1))

        await rig.outbox.flush()
        try await eventually("both batches acknowledged") { try await rig.store.pendingPoints().isEmpty }
        #expect(stub.requests.count == 2)
        #expect(await rig.hub.ingestCalls == max(0, 2 - stub.connections),
                "a reply over a reused connection without its own challenge is sent again in process")
        #expect(!rig.log.names.contains("backoff_scheduled"))
    }

    @Test func anUnverifiedSuccessIsSentInProcessWithoutBackingOff() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        let batch = try await rig.batchInFlight(count: 2)

        await rig.outbox.finishBackgroundUpload(batch, .unverified)
        #expect(try await rig.store.pendingPoints().isEmpty)
        #expect(await rig.hub.calls == [.ingest(2)], "sent through the pinned foreground transport")
        #expect(stub.requests.isEmpty, "not through the background session")
        #expect(rig.retries.requested.isEmpty)
    }

    @Test func anUnverifiedSuccessWhoseInProcessSendFailsBacksOffEachTime() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        let batch = try await rig.batchInFlight(count: 2)
        await rig.hub.script(.fail(.server(status: 500, code: "internal")), .fail(.server(status: 500, code: "internal")))

        await rig.outbox.finishBackgroundUpload(batch, .unverified)
        #expect(await rig.outbox.nextRetry == rig.clock.now.addingTimeInterval(5))
        await rig.outbox.finishBackgroundUpload(batch, .unverified)
        #expect(await rig.outbox.nextRetry == rig.clock.now.addingTimeInterval(10), "the second failure backs off further")
        #expect(await rig.hub.calls == [.ingest(2), .ingest(2)])
        #expect(stub.requests.isEmpty, "never sent again through the background session")
        #expect(try await rig.store.operation(batch)?.state == .inFlight)
        try await eventually("both delays requested") { rig.retries.requested == [5, 10] }
    }

    @Test func aReplyAfterThePairingChangedIsNotTrusted() async throws {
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
        // A new pairing with the same hub: same address and pin, a new bearer.
        try HubCredentialStore(secureStore: rig.secureStore).save(HubDeviceCredential(
            hubURL: stub.url, tlsPin: certificate.pin, deviceID: UUID(), bearer: "stub-bearer-after-re-pairing",
            expiresAt: Date().addingTimeInterval(86_400)))
        gate.signal()

        try await eventually("acknowledged after the in-process send") { try await rig.store.pendingPoints().isEmpty }
        #expect(rig.log.events.contains { $0.fields["reason"] == .string("unpinned") })
        #expect(await rig.hub.calls == [.ingest(2)])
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
    }

    @Test func aFailedInProcessAttemptKeepsTheStaleTaskAndBacksOff() async throws {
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
        #expect(await rig.outbox.nextRetry != nil)
        #expect(await rig.uploader.isUploading(1), "the background task is kept")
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

    @Test func aStaleTaskWhoseBodyIsGoneIsCancelledAndAnEmptiedBatchAcknowledged() async throws {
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
        #expect(await rig.hub.calls.isEmpty, "the delete waits while the cancelled task still exists")
        #expect(try await rig.store.operation(1)?.state == .inFlight)
        try await eventually("the cancelled task reported back") { await !rig.uploader.hasTask(1) }
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.calls == [.deleteDay(outboxDay1)])
        #expect(try await rig.store.operation(1)?.state == .acknowledged)
    }

    @Test func aRefusedRescueQuarantinesOnlyAfterTheStaleTaskReportedBack() async throws {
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
        await rig.hub.script(.fail(.rejected(status: 422, code: "invalid_feature", message: "")))
        rig.clock.advance(StoreOutbox.staleUploadAge + 1)
        await rig.outbox.flush()

        try await eventually("quarantined") { try await rig.outbox.status().quarantinedOperations == 1 }
        let names = rig.log.names
        let reportedBack = try #require(names.lastIndex(of: "task_completed"))
        let quarantined = try #require(names.firstIndex(of: "quarantined"))
        #expect(reportedBack < quarantined, "the cancelled task completed before the queue was released")
        #expect(try await rig.store.operations().first?.errorCode == "invalid_feature")
    }
}

/// Records the stale-check delays the outbox asked for; each waits until `fire()`, for at most
/// about ten seconds.
final class DeadlineSleeper: Sendable {
    private let state = Mutex<(delays: [TimeInterval], fired: Int)>(([], 0))

    var requested: [TimeInterval] { state.withLock { $0.delays } }

    func fire() { state.withLock { $0.fired = $0.delays.count } }

    var sleep: @Sendable (TimeInterval) async throws -> Void {
        { [self] delay in
            let index = state.withLock { state in
                state.delays.append(delay)
                return state.delays.count - 1
            }
            for _ in 0..<2_000 {
                if state.withLock({ $0.fired > index }) { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            throw CancellationError()
        }
    }
}
