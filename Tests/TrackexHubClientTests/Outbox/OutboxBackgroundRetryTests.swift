import Foundation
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
        #expect(stub.requests.count == 2, "a reply on a connection this process pinned is not sent again")
        #expect(!rig.log.names.contains("backoff_scheduled"))
        print("back-to-back uploads used \(stub.connections) TLS connection(s) for 2 requests")
    }

    @Test func anUnverifiedSuccessIsSentAgainAtOnceWithoutBackingOff() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        let batch = try await rig.batchInFlight(count: 2)

        await rig.outbox.finishBackgroundUpload(batch, .unverified)
        try await eventually("acknowledged after the resend") { try await rig.store.pendingPoints().isEmpty }
        #expect(stub.requests.count == 1)
        #expect(rig.retries.requested.isEmpty)
    }

    @Test func anUnverifiedSuccessIsSentAgainAtOnceOnlyOncePerBatch() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in
            .json(500, #"{"error":{"code":"internal","message":"later"}}"#)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        let batch = try await rig.batchInFlight(count: 2)

        await rig.outbox.finishBackgroundUpload(batch, .unverified)
        try await eventually("the resend failed and backs off") { await rig.outbox.nextRetry != nil }
        #expect(stub.requests.count == 1)
        await rig.outbox.finishBackgroundUpload(batch, .unverified)
        #expect(stub.requests.count == 1, "the second unverified reply backs off instead")
        #expect(rig.retries.requested == [5, 10])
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
}
