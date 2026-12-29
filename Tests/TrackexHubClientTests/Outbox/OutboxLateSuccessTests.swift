import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// What a process that ended after a refused rescue leaves behind: the batch in flight with the kept refusal, a queued
/// delete and the body file of a task whose completion was never delivered. The new session does not list the task.
private struct Unreported {
    let rig: UploadRig
    let day: LocalDay

    init(deleting day: LocalDay, stub: TLSStub, pin: String) async throws {
        let rig = try UploadRig(stub, pin: pin)
        self.rig = rig
        self.day = day
        try await rig.commit(outboxTrack(from: 0, count: 1))
        await rig.outbox.flush()
        try await eventually("the upload reached the hub") { stub.requests.count == 1 }
        _ = try await OutboxDeletionCoordinator(store: rig.store, outbox: rig.outbox, flushOnDelete: false)
            .delete(.day(day))
        await rig.hub.script(.fail(.rejected(status: 422, code: "invalid_feature", message: "")))
        rig.clock.advance(StoreOutbox.staleUploadAge + 1)
        await rig.outbox.flush()
        try #require(await rig.hub.calls == [.ingest(1)])
        let bodies = try rig.leftoverBodies.map { ($0, try Data(contentsOf: rig.bodies.appendingPathComponent($0))) }
        try #require(bodies.count == 1)
        // Stopping cancels the task and removes its body; an ended process would have left it.
        await rig.outbox.stop()
        for (name, body) in bodies { try body.write(to: rig.bodies.appendingPathComponent(name)) }
    }

    struct Relaunched {
        let outbox: StoreOutbox
        let uploader: BackgroundBatchUploader
        let sleeper: DeadlineSleeper
    }

    func relaunch() -> Relaunched {
        let uploader = BackgroundBatchUploader(
            identifier: uploadIdentifier, configuration: .ephemeral, secureStore: rig.secureStore,
            directory: rig.bodies, diagnostics: rig.log, now: rig.clock.function)
        let sleeper = DeadlineSleeper()
        let outbox = StoreOutbox(
            store: rig.store, hub: rig.hub, deviceID: outboxDeviceID, backoff: OutboxBackoff(initial: 5, maximum: 600),
            now: rig.clock.function, sleep: rig.retries.sleep, fault: nil, uploader: uploader, diagnostics: rig.log,
            deadlineSleep: sleeper.sleep)
        UploadRigRegistry.stopAtTeardown(outbox)
        return Relaunched(outbox: outbox, uploader: uploader, sleeper: sleeper)
    }

    func bodySizes() throws -> [Int] {
        try rig.leftoverBodies.map { try Data(contentsOf: rig.bodies.appendingPathComponent($0)).count }
    }

    /// Still the one batch in flight: not split, held or retired, nothing sent, and the delete behind it.
    func expectWaiting() async throws {
        #expect(try await rig.store.operation(1)?.state == .inFlight)
        #expect(try await rig.store.outboxStatus().quarantinedOperations == 0)
        #expect(!rig.log.names.contains("batch_split"))
        #expect(await rig.hub.calls == [.ingest(1)])
        #expect(try await rig.store.pendingDeletes().count == 1)
    }
}

@Suite("Outbox: a success that follows a refused rescue", .serialized, .stopsUploadRigs)
struct OutboxLateSuccessTests {
    /// The completion arrives after the new process has read its session and tried the queue.
    @Test(arguments: [BackgroundUploadOutcome.acknowledged, .failed])
    func aCompletionAfterTheRelaunchStillDecides(_ outcome: BackgroundUploadOutcome) async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            return .json(200, okReply)
        }
        let left = try await Unreported(deleting: outboxDay2, stub: stub, pin: certificate.pin)
        let process = left.relaunch()
        let (outbox, sleeper) = (process.outbox, process.sleeper)

        await outbox.flush(trigger: .relaunch)
        try await left.expectWaiting()
        #expect(try left.bodySizes() == [0], "the sweep keeps the evidence and none of its points")
        try await eventually("a check at the window's end") { sleeper.requested == [PhoneStore.landingWindow + 1] }

        await outbox.finishBackgroundUpload(1, outcome)
        let landed = outcome == .acknowledged
        #expect(try await left.rig.store.operation(1)?.state == (landed ? OutboxOperationState.acknowledged : .quarantined))
        #expect(try await left.rig.store.outboxStatus().quarantinedPoints == (landed ? 0 : 1))
        #expect(await left.rig.hub.calls == [.ingest(1)], "nothing is sent twice; the delete keeps its window")
        left.rig.clock.advance(PhoneStore.landingWindow)
        await outbox.flush()
        await outbox.flush(trigger: .relaunch)
        #expect(await left.rig.hub.calls == [.ingest(1), .deleteDay(outboxDay2)])
    }

    /// No completion ever comes: the refusal applies when one window has passed, which a further relaunch does not
    /// restart, and the delete behind the batch is sent once.
    @Test(arguments: [outboxDay1, outboxDay2])
    func aCompletionThatNeverComesEndsWithTheRefusalAfterOneWindow(day: LocalDay) async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            return .json(200, okReply)
        }
        let left = try await Unreported(deleting: day, stub: stub, pin: certificate.pin)
        let first = left.relaunch().outbox
        await first.flush(trigger: .relaunch)
        try await left.expectWaiting()
        #expect(try left.bodySizes() == [0])
        await first.stop()

        left.rig.clock.advance(60)
        let process = left.relaunch()
        let (second, sleeper) = (process.outbox, process.sleeper)
        await second.flush(trigger: .relaunch)
        try await left.expectWaiting()
        try await eventually("a check at the same end") { sleeper.requested == [PhoneStore.landingWindow - 60 + 1] }
        left.rig.clock.advance(PhoneStore.landingWindow - 61)
        await second.flush()
        try await left.expectWaiting()

        left.rig.clock.advance(1)
        sleeper.fire()
        try await eventually("the delete followed the refusal") { try await left.rig.store.pendingDeletes().isEmpty }
        await second.flush(trigger: .relaunch)
        #expect(await left.rig.hub.calls == [.ingest(1), .deleteDay(day)])
        // The delete of day 1 empties the batch, which is then retired; the other leaves its point held.
        let emptied = day == outboxDay1
        #expect(try await left.rig.store.operation(1)?.state == (emptied ? OutboxOperationState.acknowledged : .quarantined))
        #expect(try await left.rig.store.outboxStatus().quarantineReasons == (emptied ? [] : ["invalid_feature"]))
        #expect(left.rig.leftoverBodies.isEmpty)
        #expect(await second.failures == 0)
    }

    /// A guard for the order that already worked: the completion is settled before the sweep relies on the inventory.
    @Test(arguments: [false, true])
    func aCompletionBeforeOrDuringTheInventoryIsAcknowledged(during: Bool) async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            return .json(200, okReply)
        }
        let left = try await Unreported(deleting: outboxDay2, stub: stub, pin: certificate.pin)
        let process = left.relaunch()
        let (outbox, uploader) = (process.outbox, process.uploader)
        let store = left.rig.store
        if during {
            uploader.afterInventory = {
                // Not awaited: the settlement's own flush waits for this attachment.
                Task { await outbox.finishBackgroundUpload(1, .acknowledged) }
                try? await eventually("settled during the inventory") {
                    try await store.operation(1)?.state == .acknowledged
                }
            }
        } else {
            await outbox.finishBackgroundUpload(1, .acknowledged)
        }
        await outbox.flush(trigger: .relaunch)
        #expect(try await store.operation(1)?.state == .acknowledged)
        #expect(try await store.outboxStatus().quarantinedOperations == 0)
        #expect(await left.rig.hub.calls == [.ingest(1)])
    }

    /// The pass has read the batch with its refusal; the success is stored before the pass acts on what it read.
    @Test func aRefusalReadBeforeTheSuccessWasStoredIsNotApplied() async throws {
        let database = try OutboxDatabase()
        let store = try database.open()
        _ = try await store.pointSink.commit(outboxTrack(from: 0, count: 3), origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch()).id
        try await store.markInFlight(batch)
        _ = try store.withCurrentBatch(batch) { $0 }
        try await store.holdRefusal(batch, errorCode: "invalid_feature")
        let hub = ScriptedHub()
        let uploader = BackgroundBatchUploader(
            identifier: uploadIdentifier, configuration: .ephemeral, secureStore: InMemorySecureItemStore(),
            directory: database.directory.appendingPathComponent("uploads", isDirectory: true))
        let outbox = StoreOutbox(
            store: store, hub: hub, deviceID: outboxDeviceID, backoff: OutboxBackoff(initial: 5, maximum: 600),
            now: { Date() }, sleep: RetryRecorder().sleep,
            fault: { step in
                if case .inFlight(let id) = step { try await store.acknowledgeBatch(id) }
            },
            uploader: uploader, deadlineSleep: DeadlineSleeper().sleep)
        UploadRigRegistry.stopAtTeardown(outbox)

        await outbox.flush()
        #expect(await outbox.failures == 0)
        #expect(await outbox.nextRetry == nil)
        #expect(try await store.operation(batch)?.state == .acknowledged)
        #expect(try await store.pendingPoints().isEmpty)
        #expect(await hub.calls.isEmpty)
        await outbox.stop()
        withExtendedLifetime(database) {}
    }
}
