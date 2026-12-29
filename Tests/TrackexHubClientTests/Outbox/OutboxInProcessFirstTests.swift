import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// The build 14 pilot: 189 of 201 batches sat in their background task until the stale rescue sent them in
/// process. While the process runs, a batch is now sent in process and the background session only takes
/// what a suspension would cut off.
@Suite("Outbox: in-process sending first, the background session on suspension", .serialized, .stopsUploadRigs)
struct OutboxInProcessFirstTests {
    @Test func aBatchFormedWhileRunningIsAcknowledgedWithNoBackgroundTask() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin, sendsInProcess: { true })
        try await rig.commit(outboxTrack(from: 0, count: Contract.maxOverlandFeatures + 1))

        await rig.outbox.flush()

        #expect(try await rig.store.pendingPoints().isEmpty, "acknowledged within the flush, no 30 s wait")
        #expect(await rig.hub.calls == [.ingest(Contract.maxOverlandFeatures), .ingest(1)])
        #expect(stub.requests.isEmpty, "no background task was created")
        #expect(await !rig.uploader.isUploading(1))
        #expect(!rig.log.events.contains { $0.fields["session"] == .string("background") })
        #expect(!rig.log.names.contains("handed_over"))
        #expect(rig.leftoverBodies.isEmpty)
    }

    @Test func aSendCutOffBySuspensionIsHandedToTheBackgroundSessionAndAcknowledgedOnce() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let expiry = BackgroundTimeExpiry()
        let rig = try UploadRig(stub, pin: certificate.pin, sendsInProcess: { true }, runWithBackgroundTime: { body in
            try await BackgroundTimeExpiry.$current.withValue(expiry) { try await body() }
        })
        await rig.hub.script(.waitForCancellation)
        try await rig.commit(outboxTrack(from: 0, count: 2))

        let outbox = rig.outbox
        let flush = Task { await outbox.flush() }
        try await eventually("the in-process send started") { await rig.hub.ingestCalls == 1 }
        expiry.expire()
        await flush.value

        #expect(rig.log.events.contains {
            $0.fields["event"] == .string("handed_over") && $0.fields["reason"] == .string("suspension")
        })
        try await eventually("the background task's completion acknowledged it") {
            try await rig.store.operation(1)?.state == .acknowledged
        }
        #expect(stub.requests.count == 1)
        #expect(stub.requests.first?.body == (try OverlandCodec.encodeUpload(outboxTrack(from: 0, count: 2), install: outboxDeviceID)))
        #expect(await rig.hub.ingestCalls == 1, "the cut-off send is not repeated in process")
        #expect(try await rig.store.pendingPoints().isEmpty)
        #expect(rig.log.names.count { $0 == "acknowledged" } == 1)
    }

    @Test func cancelledSendWithFailedPreparationKeepsLandingWindow() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let expiry = BackgroundTimeExpiry()
        let rig = try UploadRig(stub, pin: certificate.pin, sendsInProcess: { true }, runWithBackgroundTime: { body in
            try await BackgroundTimeExpiry.$current.withValue(expiry) { try await body() }
        })
        try await rig.commit(outboxTrack(from: 0, count: 2))
        await rig.hub.script(.waitForCancellation)
        let outbox = rig.outbox
        let flush = Task { await outbox.flush() }
        try await eventually("the in-process send started") { await rig.hub.ingestCalls == 1 }
        try HubCredentialStore(secureStore: rig.secureStore).delete()
        expiry.expire()
        await flush.value
        let nextDelete = try await rig.store.deleteLocally(.day(outboxDay1))
        #expect(try await rig.store.landingDeadline(beforeDelete: nextDelete.id.rawValue) != nil)
    }

    @Test func cancelledSendWithWatchGapKeepsLandingWindow() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let expiry = BackgroundTimeExpiry()
        let rig = try UploadRig(stub, pin: certificate.pin, sendsInProcess: { true }, runWithBackgroundTime: { body in
            try await BackgroundTimeExpiry.$current.withValue(expiry) { try await body() }
        })
        let install = UUID()
        var hidden = outboxTrack(from: 10, count: 1, startMetres: 150)[0]
        hidden.source = .watch
        var successor = outboxTrack(from: 30, count: 1, startMetres: 300)[0]
        successor.source = .watch
        let deletion = try await rig.store.deleteLocally(.area(ZoneCircle(centre: hidden.coordinate, radiusMetres: 20)))
        try await rig.store.markInFlight(deletion.id.rawValue)
        try await rig.store.acknowledgeDelete(deletion.id.rawValue, hubDeleted: 0)
        _ = try await rig.store.pointSink.commit([hidden, successor], origin: .watch(
            WatchBatchKey(installID: install, seq: 1)), endOfStream: true)
        await rig.hub.script(.waitForCancellation)
        let outbox = rig.outbox
        let flush = Task { await outbox.flush() }
        try await eventually("the in-process send started") { await rig.hub.ingestCalls == 1 }
        expiry.expire()
        await flush.value
        let nextDelete = try await rig.store.deleteLocally(.day(outboxDay1))
        #expect(try await rig.store.landingDeadline(beforeDelete: nextDelete.id.rawValue) != nil)
    }

    @Test func aBatchWhoseTimeHadAlreadyRunOutGoesStraightToTheBackgroundSession() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin, sendsInProcess: { true }, runWithBackgroundTime: { body in
            let expiry = BackgroundTimeExpiry()
            expiry.expire()
            try await BackgroundTimeExpiry.$current.withValue(expiry) { try await body() }
        })
        try await rig.commit(outboxTrack(from: 0, count: 2))

        await rig.outbox.flush()
        try await eventually("acknowledged by the task") { try await rig.store.pendingPoints().isEmpty }
        #expect(await rig.hub.calls.isEmpty)
        #expect(stub.requests.count == 1)
    }

    @Test func aTaskLeftFromASuspensionIsSentInProcessAtOnceWhenTheAppRunsAgain() async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            return .json(200, okReply)
        }
        let running = Mutex(false)
        let rig = try UploadRig(stub, pin: certificate.pin, sendsInProcess: { running.withLock { $0 } })
        try await rig.commit(outboxTrack(from: 0, count: 2))

        await rig.outbox.flush()
        try await eventually("the background task reached the hub") { stub.requests.count == 1 }
        #expect(rig.log.events.contains {
            $0.fields["event"] == .string("handed_over") && $0.fields["reason"] == .string("not_running")
        })
        #expect(await rig.hub.calls.isEmpty)

        running.withLock { $0 = true }
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.calls == [.ingest(2)], "no stale age to wait out")
        #expect(try await rig.store.operation(1)?.state == .acknowledged)
        try await eventually("the background task was cancelled") { await !rig.uploader.isUploading(1) }
    }
}
