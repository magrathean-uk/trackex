import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

@Suite("Outbox background uploads: the in-process rescue of a stale task", .serialized, .stopsUploadRigs)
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
        defer { gate.signal() }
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
        let retained = outboxTrack(from: 86_400, count: 2)
        try await rig.commit(outboxTrack(from: 0, count: 3) + Array(retained.prefix(1)))
        let watchFixture = fixture("watch/valid/point--watch-fix.json")
        var watch = try JSONDecoder().decode(Point.self, from: Data(contentsOf: watchFixture))
        watch.timestamp = try #require(retained.last).timestamp
        let watchInstall = UUID()
        let origin = PointOrigin.watch(WatchBatchKey(installID: watchInstall, seq: 1))
        try #require(try await rig.store.pointSink.commit([watch], origin: origin, endOfStream: true).stored == 1)

        await rig.outbox.flush()
        try await eventually("the upload reached the hub") { stub.requests.count == 1 }
        let request = try #require(stub.requests.first)
        let submitted = try #require(try OverlandCodec.decode(request.body).first { $0.point.source == .watch })
        let submittedWatchIdentity = submitted.deviceID == watchInstall.uuidString
        #expect(submittedWatchIdentity)
        let deletions = OutboxDeletionCoordinator(store: rig.store, outbox: rig.outbox, flushOnDelete: false)
        _ = try await deletions.delete(.day(outboxDay1))
        #expect(try await rig.store.batchPoints(1).count == 2, "the deletion removed three of the batch's points")

        rig.clock.advance(StoreOutbox.staleUploadAge + 1)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(5)], "the whole submitted body; the delete waits for the cancelled task")
        let replayed = await rig.hub.stored.keys.filter { $0.source == .watch }
        let reusedIdentity = replayed.map(\.device) == [submitted.deviceID]
        #expect(reusedIdentity)
        #expect(try await rig.store.operation(1)?.state == .acknowledged)
        // The cancelled task's own request may still land (#91): the delete is sent once it cannot.
        #expect(try await deletions.pending().count == 1)
        rig.clock.advance(PhoneStore.landingWindow)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(5), .deleteDay(outboxDay1)])
        #expect(await rig.hub.stored.count == 2, "the hub delete covers every point the stale task could deliver")
        #expect(try await deletions.pending().isEmpty)
    }

}

/// One Watch reading under its installation; positions in units of 1e-7 degrees.
private struct WatchReading: Equatable, Comparable {
    let install: String
    let milliseconds: Int64
    let latitude: Int
    let longitude: Int

    init(_ install: String, _ point: Point) {
        self.install = install
        milliseconds = point.timestamp.epochMilliseconds
        latitude = Int((point.latitude * 1e7).rounded())
        longitude = Int((point.longitude * 1e7).rounded())
    }

    static func < (lhs: WatchReading, rhs: WatchReading) -> Bool {
        (lhs.install, lhs.milliseconds, lhs.latitude, lhs.longitude)
            < (rhs.install, rhs.milliseconds, rhs.latitude, rhs.longitude)
    }
}

extension OutboxStaleRescueTests {
    @Test func equalTimeWatchInstallsSurviveMaterialisationSubmissionAndRescue() async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            return .json(200, okReply)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        let identity = UploadIdentity(install: outboxDeviceID)
        var watch = try JSONDecoder().decode(Point.self, from: Data(contentsOf: fixture("watch/valid/point--watch-fix.json")))
        watch.source = .watch
        var batches: [(Point, PointOrigin)] = []
        var readings: [WatchReading] = []
        for install in [UUID(), UUID()] {
            let origin = PointOrigin.watch(WatchBatchKey(installID: install, seq: 1))
            // Each Watch measures its own position.
            watch.latitude += 0.00001
            #expect(try await rig.store.pointSink.commit([watch], origin: origin, endOfStream: true).stored == 1)
            batches.append((watch, origin))
            readings.append(WatchReading(install.uuidString, watch))
        }
        // The same Watch batches delivered again add nothing.
        for (point, origin) in batches {
            #expect(try await rig.store.pointSink.commit([point], origin: origin, endOfStream: true).stored == 0)
        }
        let expected = readings.sorted()
        let pending = try await rig.store.pendingPoints()
        #expect(pending.map { WatchReading(identity.deviceID(for: $0), $0) }.sorted() == expected)
        let batch = try #require(try await rig.store.formBatch())
        let materialised = try await rig.store.batchPoints(batch.id)
        #expect(materialised.map { WatchReading(identity.deviceID(for: $0), $0) }.sorted() == expected)
        await rig.outbox.flush()
        try await eventually("submitted") { stub.requests.count == 1 }
        let submitted = try OverlandCodec.decode(try #require(stub.requests.first).body)
        #expect(submitted.map { WatchReading($0.deviceID, $0.point) }.sorted() == expected)
        rig.clock.advance(StoreOutbox.staleUploadAge + 1)
        await rig.outbox.flush()
        let rescued = await rig.hub.stored
        #expect(rescued.map { WatchReading($0.key.device, $0.value) }.sorted() == expected)
        // The stale task's own body landing after the rescue changes nothing.
        let replay = submitted.map { record in
            var point = record.point
            point.uploadDeviceID = record.deviceID
            return point
        }
        try await rig.hub.ingest(replay, identity: identity)
        let replayed = await rig.hub.stored
        #expect(replayed.map { WatchReading($0.key.device, $0.value) }.sorted() == expected)
        #expect(await rig.hub.repeatedFeatures == 2)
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
        #expect(await rig.hub.calls == [.ingest(3)])
        #expect(try await rig.store.operation(1)?.state == .acknowledged)
        #expect(try await deletions.pending().count == 1, "the cancelled task may still land (#91)")
        rig.clock.advance(PhoneStore.landingWindow)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(3), .deleteDay(outboxDay1)])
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

    @Test func aRefusedRescueGoesThroughTheSplitAndItsBudgetInsteadOfRepeating() async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<16 { gate.signal() } }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            return .json(400, #"{"error":{"code":"invalid_body","message":"bad"}}"#)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        try await rig.commit(outboxTrack(from: 0, count: 4))
        await rig.hub.refuseEverything()

        await rig.outbox.flush()
        // 4 points: three splits, then four single points; each piece is rescued once, refused, and
        // settled by its own task's refusal.
        for piece in 1...7 {
            try await eventually("piece \(piece) is with its task") { stub.requests.count == piece }
            rig.clock.advance(StoreOutbox.staleUploadAge + 1)
            await rig.outbox.flush()
            #expect(await rig.hub.ingestCalls == piece)
            gate.signal()
        }
        try await eventually("every point held") { try await rig.outbox.status().quarantinedPoints == 4 }
        #expect(await rig.hub.ingestCalls == 7)
        #expect(stub.requests.count == 7)
        #expect(try await rig.outbox.status().queuedOperations == 0)
        #expect(rig.log.names.filter { $0 == "batch_split" }.count == 3)
    }
}
