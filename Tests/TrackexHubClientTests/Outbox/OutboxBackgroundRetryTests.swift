import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

@Suite("Outbox background uploads: busy replies, unverified replies and stale tasks", .serialized, .stopsUploadRigs)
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

    @Test func refusalsWithoutPinProofAreCountedAndTheThirdHoldsTheBatch() async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { gate.signal() } }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            return .json(400, #"{"error":{"code":"invalid_body","message":"bad"}}"#)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 1))

        await rig.outbox.flush()
        for attempt in 1...3 {
            try await eventually("upload \(attempt) reached the hub") { stub.requests.count == attempt }
            // A new pairing with the same hub while the task runs: its reply has no proof for the current one.
            try HubCredentialStore(secureStore: rig.secureStore).save(HubDeviceCredential(
                hubURL: stub.url, tlsPin: certificate.pin, deviceID: UUID(), bearer: "stub-bearer-\(attempt)",
                expiresAt: Date().addingTimeInterval(86_400)))
            gate.signal()
            guard attempt < 3 else { break }
            try await eventually("backing off") { await rig.outbox.nextRetry != nil }
            #expect(try await rig.outbox.status().quarantinedOperations == 0, "one unverified refusal is not trusted")
            await rig.outbox.flush(trigger: .backgroundSession)
        }
        try await eventually("held after the third") { try await rig.outbox.status().quarantinedOperations == 1 }
        #expect(stub.requests.count == 3)
        #expect(await rig.hub.calls.isEmpty)
        #expect(try await rig.outbox.status().quarantineReasons == ["unverified_refusal"])
        await rig.outbox.flush(trigger: .relaunch)
        #expect(stub.requests.count == 3, "the held batch is not sent again by itself")
    }

    @Test func aConnectionLostAfterRefusalHeadersIsCountedAndTheThirdHoldsTheBatch() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in
            StubResponse.json(400, #"{"error":{"code":"invalid_body","message":"bad"}}"#).cutInBody()
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 1))

        await rig.outbox.flush()
        for attempt in 1...2 {
            try await eventually("upload \(attempt) backing off") { await rig.outbox.nextRetry != nil }
            #expect(try await rig.outbox.status().quarantinedOperations == 0, "one cut refusal is not trusted")
            #expect(stub.requests.count == attempt)
            await rig.outbox.flush(trigger: .backgroundSession)
        }
        try await eventually("held after the third") { try await rig.outbox.status().quarantinedOperations == 1 }
        #expect(stub.requests.count == 3)
        #expect(await rig.hub.calls.isEmpty)
        #expect(try await rig.outbox.status().quarantineReasons == ["unverified_refusal"])
        #expect(rig.log.events.contains { $0.fields["reason"] == .string("transport_after_refusal") })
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
