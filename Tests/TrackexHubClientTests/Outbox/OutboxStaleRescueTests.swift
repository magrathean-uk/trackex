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

    @Test func equalTimeWatchInstallsSurviveMaterialisationSubmissionAndRescue() async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            return .json(200, okReply)
        }
        let rig = try UploadRig(stub, pin: certificate.pin)
        let first = UUID()
        let second = UUID()
        var watch = try JSONDecoder().decode(Point.self, from: Data(contentsOf: fixture("watch/valid/point--watch-fix.json")))
        watch.source = .watch
        for install in [first, second] {
            let origin = PointOrigin.watch(WatchBatchKey(installID: install, seq: 1))
            #expect(try await rig.store.pointSink.commit([watch], origin: origin, endOfStream: true).stored == 1)
        }
        let expected = Set([first.uuidString, second.uuidString])
        let pending = try await rig.store.pendingPoints()
        #expect(Set(pending.map { UploadIdentity(install: outboxDeviceID).deviceID(for: $0) }) == expected)
        let batch = try #require(try await rig.store.formBatch())
        let materialised = try await rig.store.batchPoints(batch.id)
        #expect(Set(materialised.map { UploadIdentity(install: outboxDeviceID).deviceID(for: $0) }) == expected)
        await rig.outbox.flush()
        try await eventually("submitted") { stub.requests.count == 1 }
        let submitted = try OverlandCodec.decode(try #require(stub.requests.first).body)
        #expect(Set(submitted.map(\.deviceID)) == expected)
        rig.clock.advance(StoreOutbox.staleUploadAge + 1)
        await rig.outbox.flush()
        let rescued = await rig.hub.stored.keys.filter { $0.source == .watch }
        #expect(Set(rescued.map(\.device)) == expected)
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
