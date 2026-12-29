import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

let uploadIdentifier = "com.magrathean.trackex.outbox.tests"
let stubBearer = "stub-bearer-for-outbox-upload-tests"

/// A store, an outbox and a `BackgroundBatchUploader` paired with a local TLS stub. The uploader runs
/// on a foreground session configuration; its delegate path is the one the background session uses.
struct UploadRig {
    let database: OutboxDatabase
    let store: PhoneStore
    let hub = ScriptedHub()
    let clock = OutboxClock()
    let retries = RetryRecorder()
    let log = TransferLog()
    let secureStore = InMemorySecureItemStore()
    let uploader: BackgroundBatchUploader
    let outbox: StoreOutbox

    var bodies: URL { database.directory.appendingPathComponent("uploads", isDirectory: true) }

    /// `sendsInProcess` defaults to false: these tests drive the background session, as when the system
    /// launched the app for it.
    init(_ stub: TLSStub, pin: String,
         deadlineSleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         sendsInProcess: @escaping @Sendable () async -> Bool = { false },
         runWithBackgroundTime: @escaping OutboxBackgroundTime = { body in try await body() },
         fault: (@Sendable (OutboxStep) async throws -> Void)? = nil,
         paused: @escaping @Sendable () -> Bool = { false }
    ) throws {
        try self.init(hubURL: stub.url, pin: pin, deadlineSleep: deadlineSleep, sendsInProcess: sendsInProcess,
                      runWithBackgroundTime: runWithBackgroundTime, fault: fault, paused: paused)
    }

    /// A rig for a test that sends nothing over TLS: its pairing names the loopback discard port.
    static func withoutStub() throws -> UploadRig {
        try UploadRig(hubURL: URL(string: "https://127.0.0.1:9")!, pin: String(repeating: "0", count: 64))
    }

    private init(
        hubURL: URL, pin: String,
        deadlineSleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        sendsInProcess: @escaping @Sendable () async -> Bool = { false },
        runWithBackgroundTime: @escaping OutboxBackgroundTime = { body in try await body() },
        fault: (@Sendable (OutboxStep) async throws -> Void)? = nil,
        paused: @escaping @Sendable () -> Bool = { false }
    ) throws {
        let teardown = try #require(UploadRigRegistry.current, "The suite needs .stopsUploadRigs")
        database = try OutboxDatabase()
        store = try PhoneStore.inMemory(clock: clock.function)
        try HubCredentialStore(secureStore: secureStore).save(HubDeviceCredential(
            hubURL: hubURL, tlsPin: pin, deviceID: UUID(), bearer: stubBearer,
            expiresAt: Date().addingTimeInterval(86_400)))
        uploader = BackgroundBatchUploader(
            identifier: uploadIdentifier, configuration: .ephemeral, secureStore: secureStore,
            directory: database.directory.appendingPathComponent("uploads", isDirectory: true), diagnostics: log,
            now: clock.function)
        outbox = StoreOutbox(
            store: store, hub: hub, deviceID: outboxDeviceID, backoff: OutboxBackoff(initial: 5, maximum: 600),
            now: clock.function, sleep: retries.sleep, fault: fault, uploader: uploader, diagnostics: log,
            runWithBackgroundTime: runWithBackgroundTime, deadlineSleep: deadlineSleep, paused: paused,
            sendsInProcess: sendsInProcess)
        teardown.add(self)
    }

    func commit(_ points: [Point]) async throws {
        let receipt = try await store.pointSink.commit(points, origin: .phone, endOfStream: true)
        #expect(receipt.stored == points.count)
    }

    /// A batch of `count` points marked in flight with no upload task, the uploader attached first.
    func batchInFlight(count: Int) async throws -> Int64 {
        await outbox.flush()
        try await commit(outboxTrack(from: 0, count: count))
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        return batch.id
    }

    var leftoverBodies: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: bodies.path)) ?? []).sorted()
    }
}

let okReply = #"{"result":"ok"}"#

@Suite("Outbox background URLSession uploads against a local TLS stub", .serialized, .stopsUploadRigs)
struct OutboxBackgroundUploadTests {
    @Test func batchesUploadFromAFileAndCompletionAcknowledgesAndContinuesTheFlush() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        let points = outboxTrack(from: 0, count: Contract.maxOverlandFeatures + 1)
        try await rig.commit(points)

        await rig.outbox.flush()
        try await eventually("both batches acknowledged") { try await rig.store.pendingPoints().isEmpty }

        let completed = rig.log.events.filter { $0.fields["event"] == .string("task_completed") }
        #expect(completed.count == 2)
        #expect(completed.allSatisfy { $0.fields["http_status"] == .int(200) && $0.fields["duration"] != nil })
        #expect(rig.log.events.contains { $0.fields["session"] == .string("foreground") })
        let requests = stub.requests
        #expect(requests.count == 2, "the completion of the first upload flushed the second batch")
        #expect(requests.allSatisfy { $0.method == "POST" && $0.path == "/v1/ingest/overland" })
        #expect(requests.allSatisfy { $0.header("Authorization") == "Bearer \(stubBearer)" })
        let head = Array(points.prefix(Contract.maxOverlandFeatures))
        let tail = Array(points.dropFirst(Contract.maxOverlandFeatures))
        let expectedBodies = try [head, tail].map { try OverlandCodec.encodeUpload($0, install: outboxDeviceID) }
        #expect(requests.map(\.body) == expectedBodies)
        #expect(await rig.hub.calls.isEmpty, "batches go through the uploader, not HubAPI.ingest")
        #expect(try await rig.outbox.status() == OutboxStatus(lastUploadAt: rig.clock.now))
        try await eventually("request bodies removed") { rig.leftoverBodies.isEmpty }
    }

    @Test func aRefusedUploadIsQuarantinedWithItsPointsKept() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in
            .json(422, #"{"error":{"code":"invalid_feature","message":"bad"}}"#)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 1))

        await rig.outbox.flush()
        try await eventually("quarantined") { try await rig.outbox.status().quarantinedOperations == 1 }

        #expect(rig.log.names.contains("quarantined"))
        #expect(rig.log.events.contains { $0.fields["http_status"] == .int(422) })
        #expect(try await rig.store.operations().first?.errorCode == "invalid_feature")
        #expect(try await rig.store.pendingPoints().count == 1, "quarantined points are kept")
        #expect(await rig.outbox.nextRetry == nil)
        await rig.outbox.flush(trigger: .relaunch)
        #expect(stub.requests.count == 1, "a refused batch is never sent again")
    }

    @Test func aRefusedBackgroundUploadOfSeveralPointsIsSplitUntilEachPointIsHeld() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in
            .json(400, #"{"error":{"code":"invalid_body","message":"bad"}}"#)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 3))

        await rig.outbox.flush()
        try await eventually("every piece held") { try await rig.outbox.status().quarantinedPoints == 3 }
        #expect(rig.log.names.contains("batch_split"))
        #expect(try await rig.outbox.status().quarantinedOperations == 3)
        #expect(stub.requests.count == 5, "3 points: two refused splits, then three single points")
        #expect(try await rig.outbox.status().quarantineReasons == ["invalid_body"])
    }

    @Test func sendAgainWhileTheRefusalIsStillSettlingSendsTheBatchAgain() async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let answered = Mutex(0)
        let stub = try await TLSStub(certificate: certificate) { _ in
            let first = answered.withLock { count in
                count += 1
                return count == 1
            }
            guard first else { return .json(200, okReply) }
            gate.wait()
            return .json(400, #"{"error":{"code":"invalid_body","message":"bad"}}"#)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 1))
        await rig.outbox.flush()
        try await eventually("the upload reached the hub") { stub.requests.count == 1 }
        // A delete behind the batch holds the settling flush at the hub while the refusal's callback is open.
        _ = try await OutboxDeletionCoordinator(store: rig.store, outbox: rig.outbox, flushOnDelete: false)
            .delete(.day(outboxDay2))
        await rig.hub.hold()
        gate.signal()
        await rig.hub.waitUntilHeld()
        #expect(try await rig.outbox.status().quarantinedPoints == 1)
        #expect(await rig.uploader.isUploading(1), "the refusal is still being settled")

        let outbox = rig.outbox
        let again = Task { try await outbox.sendQuarantinedAgain() }
        try await eventually("requeued") { try await rig.outbox.status().quarantinedOperations == 0 }
        await rig.hub.release()
        #expect(try await again.value == 1)
        try await eventually("sent again and acknowledged") { try await rig.store.pendingPoints().isEmpty }
        #expect(stub.requests.count == 2)
        #expect(await rig.hub.calls == [.deleteDay(outboxDay2)])
    }

    @Test func aFailedUploadBacksOffAndIsSentAgainOnTheNextChance() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in
            .json(500, #"{"error":{"code":"internal","message":"later"}}"#)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 2))

        await rig.outbox.flush()
        try await eventually("backing off") { await rig.outbox.nextRetry != nil }
        try await eventually("the retry delay was requested") { rig.retries.requested == [5] }
        #expect(rig.log.events.contains {
            $0.fields["http_status"] == .int(500) && $0.fields["path_status"] != nil && $0.fields["reason"] == .string("server")
        })
        #expect(try await rig.store.operations().first?.state == .inFlight)
        #expect(try await rig.store.pendingPoints().count == 2)

        stub.respond { _ in .json(200, okReply) }
        await rig.outbox.flush(trigger: .backgroundSession)
        try await eventually("acknowledged after the retry") { try await rig.store.pendingPoints().isEmpty }
        #expect(stub.requests.count == 2)
    }

    @Test func aMalformedSuccessReplyIsNotAnAcknowledgement() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, #"{"result":"maybe"}"#) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 2))

        await rig.outbox.flush()
        try await eventually("backing off") { await rig.outbox.nextRetry != nil }
        #expect(try await rig.store.pendingPoints().count == 2)
    }

    @Test func aCertificateOtherThanThePinnedOneGetsNoRequestAndNoAcknowledgement() async throws {
        let certificate = try StubCertificate.hub.get()
        let other = try StubCertificate.other.get()
        let stub = try await TLSStub(certificate: other) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 2))

        await rig.outbox.flush()
        try await eventually("backing off") { await rig.outbox.nextRetry != nil }
        #expect(stub.requests.isEmpty, "nothing was sent over the unpinned connection")
        #expect(rig.log.events.contains { $0.fields["reason"] == .string("transport") })
        #expect(try await rig.store.pendingPoints().count == 2)
        #expect(try await rig.store.operations().first?.state == .inFlight)
        #expect(try HubCredentialStore(secureStore: rig.secureStore).load()?.certificateChanged == true, "the app can say why")
    }

    @Test func a401MarksTheRePairAndStopsFurtherUploads() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in
            .json(401, #"{"error":{"code":"unauthorized","message":"revoked"}}"#)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 2))

        await rig.outbox.flush()
        try await eventually("backing off") { await rig.outbox.nextRetry != nil }
        #expect(try HubCredentialStore(secureStore: rig.secureStore).load()?.rePairRequired == true)
        #expect(try await rig.outbox.status().quarantinedOperations == 0, "a 401 is not a refusal of the batch")

        await rig.outbox.flush(trigger: .relaunch)
        #expect(stub.requests.count == 1, "no bearer request after the 401")
        #expect(try await rig.store.pendingPoints().count == 2)
    }

    @Test func aBatchWhoseUploadIsStillRunningIsNotSentTwice() async throws {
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
        await rig.outbox.flush(trigger: .relaunch)
        await rig.outbox.flush(trigger: .backgroundSession)
        #expect(stub.requests.count == 1)
        #expect(try await rig.store.operations().first?.state == .inFlight)

        gate.signal()
        try await eventually("acknowledged") { try await rig.store.pendingPoints().isEmpty }
        #expect(stub.requests.count == 1)
    }

    @Test func aDeletionThatEmptiesTheBatchInUploadWaitsForThatUploadBeforeTheHubDelete() async throws {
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
        let deletions = OutboxDeletionCoordinator(store: rig.store, outbox: rig.outbox, flushOnDelete: true)
        let ticket = try await deletions.delete(.day(outboxDay1))
        #expect(ticket.localDeleted == 3)
        #expect(try await rig.store.batchPoints(1).isEmpty, "the deletion emptied the batch in upload")

        await rig.outbox.flush(trigger: .relaunch)
        await rig.outbox.flush(trigger: .backgroundSession)
        #expect(await rig.hub.calls.isEmpty, "no hub delete while the upload that holds the points runs")
        #expect(try await rig.store.operation(1)?.state == .inFlight)
        #expect(try await deletions.state(of: ticket.id) == .pending(localDeleted: 3))

        gate.signal()
        try await eventually("the hub delete followed the upload") { try await deletions.pending().isEmpty }
        #expect(await rig.hub.calls == [.deleteDay(outboxDay1)])
        #expect(try await rig.store.operation(1)?.state == .acknowledged)
        #expect(stub.requests.count == 1, "the emptied batch was not sent again")
    }

}

extension OutboxBackgroundUploadTests {
    @Test func theSystemCompletionHandlerRunsAfterTheEventsAndTheirBatchesSettled() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let reachedSettlement = Mutex(false)
        let (hold, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let rig = try UploadRig(stub, pin: certificate.pin, fault: { step in
            guard case .replied = step else { return }
            reachedSettlement.withLock { $0 = true }
            for await _ in hold {}
        })
        try await rig.commit(outboxTrack(from: 0, count: 2))
        let called = Mutex(0)

        #expect(await rig.outbox.handleBackgroundSessionEvents(identifier: "another.session") {
            called.withLock { $0 += 1 }
        } == false)
        #expect(stub.requests.isEmpty)

        #expect(await rig.outbox.handleBackgroundSessionEvents(identifier: uploadIdentifier) {
            called.withLock { $0 += 1 }
        })
        try await eventually("the reply is being settled") { reachedSettlement.withLock { $0 } }
        #expect(called.withLock { $0 } == 0)

        rig.uploader.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(called.withLock { $0 } == 0, "the batch is still settling")

        release.finish()
        try await eventually("acknowledged") { try await rig.store.pendingPoints().isEmpty }
        try await eventually("the system completion handler ran") { called.withLock { $0 } == 1 }
    }

    @Test func aFinishSignalThatArrivesBeforeTheSystemHandlerIsKeptForIt() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 2))
        let called = Mutex(0)

        rig.uploader.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
        #expect(await rig.outbox.handleBackgroundSessionEvents(identifier: uploadIdentifier) {
            called.withLock { $0 += 1 }
        })
        try await eventually("acknowledged") { try await rig.store.pendingPoints().isEmpty }
        try await eventually("the system completion handler ran") { called.withLock { $0 } == 1 }
    }

    @Test func twoCompletionsForOneBatchSettleItOnce() async throws {
        let rig = try UploadRig.withoutStub()
        let batch = try await rig.batchInFlight(count: 2)

        let outbox = rig.outbox
        async let first: Void = outbox.finishBackgroundUpload(batch, .acknowledged)
        async let second: Void = outbox.finishBackgroundUpload(batch, .acknowledged)
        _ = await (first, second)
        #expect(try await rig.store.operation(batch)?.state == .acknowledged)
        #expect(await rig.outbox.nextRetry == nil, "the second completion is a no-op, not a failure")
        #expect(rig.retries.requested.isEmpty)
        #expect(rig.log.names.filter { $0 == "acknowledged" }.count == 1)
    }

    @Test func aCompletionForABatchNoLongerInFlightChangesNothing() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 2))
        await rig.outbox.flush()
        try await eventually("acknowledged") { try await rig.store.pendingPoints().isEmpty }
        let operation = try #require(try await rig.store.operation(1))

        await rig.outbox.finishBackgroundUpload(operation.id, .rejected(code: "late_duplicate"))
        #expect(try await rig.store.operation(operation.id)?.state == .acknowledged)
        #expect(try await rig.outbox.status().quarantinedOperations == 0)
    }
}
