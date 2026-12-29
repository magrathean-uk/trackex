import Foundation
import SQLite3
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
        #expect(try await rig.store.operation(1)?.errorCode == "invalid_feature")
        #expect(try await deletions.pending().count == 1)

        // A relaunch: the old owners stop, then a new uploader and outbox over the same store find no task for the
        // batch, so the refusal stands.
        await rig.outbox.stop()
        let uploader = BackgroundBatchUploader(
            identifier: uploadIdentifier, configuration: .ephemeral, secureStore: rig.secureStore,
            directory: rig.bodies, diagnostics: rig.log, now: rig.clock.function)
        let sleeper = DeadlineSleeper()
        let relaunched = StoreOutbox(
            store: rig.store, hub: rig.hub, deviceID: outboxDeviceID, backoff: OutboxBackoff(initial: 5, maximum: 600),
            now: rig.clock.function, sleep: rig.retries.sleep, fault: nil, uploader: uploader, diagnostics: rig.log,
            deadlineSleep: sleeper.sleep)
        UploadRigRegistry.stopAtTeardown(relaunched)
        await relaunched.flush(trigger: .relaunch)
        // The task that ended with no reply may still land (#91): the delete is sent once it cannot.
        #expect(try await rig.store.operation(1)?.state == .acknowledged, "the refused batch settled")
        #expect(await relaunched.failures == 0)
        #expect(await rig.hub.calls == [.ingest(3)])
        #expect(try await deletions.pending().count == 1)
        try await eventually("a check at the window's end") { sleeper.requested == [PhoneStore.landingWindow + 1] }
        let held = HeldDelete(outbox: relaunched, store: rig.store, hub: rig.hub, clock: rig.clock)
        try await held.expectSentOnce(outboxDay1, following: [.ingest(3)])
        #expect(stub.requests.count == 1)
        await relaunched.stop()
    }

    /// A new process over a kept refusal whose task is gone, where its first attempt cannot write the store: either the
    /// handoff marks or the refused batch's new state. The retry settles it from the stored code alone.
    @Test(arguments: [RefusalWrite.marks, .state], [true, false])
    func aKeptRefusalIsSettledByTheRetryAfterARelaunchThatCouldNotWrite(_ write: RefusalWrite, emptied: Bool)
        async throws {
        // The delete empties the refused batch, or names another day and leaves its point.
        let day = emptied ? outboxDay1 : outboxDay2
        let left = try await KeptRefusal(deleting: day)
        let (database, store, batch, hub) = (left.database, left.store, left.batch, left.hub)
        let (clock, outbox) = (left.clock, left.outbox)
        let column = write == .marks ? "handed_off" : "state"
        try execute("""
            CREATE TRIGGER refuse_write BEFORE UPDATE OF \(column) ON outbox_operation WHEN OLD.id = \(batch)
            BEGIN SELECT RAISE(ABORT, 'refused'); END
            """, at: database.path)

        await outbox.flush(trigger: .relaunch)
        #expect(await outbox.failures == 1)
        #expect(await outbox.nextRetry == clock.now.addingTimeInterval(5))
        #expect(try await store.operation(batch)?.state == .inFlight)
        #expect(try await store.operation(batch)?.errorCode == "invalid_feature")
        #expect(await hub.calls.isEmpty)

        try execute("DROP TRIGGER refuse_write", at: database.path)
        await outbox.flush(trigger: .relaunch)
        #expect(await outbox.failures == 0)
        let settled = try await store.operation(batch)
        #expect(settled?.state == (emptied ? OutboxOperationState.acknowledged : .quarantined))
        #expect(try await store.outboxStatus().quarantineReasons == (emptied ? [] : ["invalid_feature"]))
        #expect(await hub.calls.isEmpty, "the delete waits out the window")

        let held = HeldDelete(outbox: outbox, store: store, hub: hub, clock: clock)
        try await held.expectSentOnce(day, following: [])
        await outbox.stop()
        withExtendedLifetime(database) {}
    }
}

/// A queued delete behind a settled refusal, with the outbox that now owns the store.
private struct HeldDelete {
    let outbox: StoreOutbox
    let store: PhoneStore
    let hub: ScriptedHub
    let clock: OutboxClock

    /// Held until the last second of the landing window, then sent exactly once; nothing else is sent.
    func expectSentOnce(_ day: LocalDay, following calls: [ScriptedHub.Call]) async throws {
        clock.advance(PhoneStore.landingWindow - 1)
        await outbox.flush()
        #expect(await hub.calls == calls, "not before the whole window")
        #expect(try await store.pendingDeletes().count == 1)
        clock.advance(1)
        await outbox.flush()
        await outbox.flush(trigger: .relaunch)
        #expect(await hub.calls == calls + [.deleteDay(day)])
        #expect(try await store.pendingDeletes().isEmpty)
    }
}

/// What an earlier process left: a batch handed to a task that is gone, its kept refusal and a queued delete, with a
/// new outbox over that store file.
private struct KeptRefusal {
    let database: OutboxDatabase
    let store: PhoneStore
    let batch: Int64
    let hub = ScriptedHub()
    let clock = OutboxClock()
    let outbox: StoreOutbox

    init(deleting day: LocalDay) async throws {
        database = try OutboxDatabase()
        store = try PhoneStore(path: database.path, clock: clock.function)
        _ = try await store.pointSink.commit(outboxTrack(from: 0, count: 1), origin: .phone, endOfStream: true)
        batch = try #require(try await store.formBatch()).id
        try await store.markInFlight(batch)
        _ = try store.withCurrentBatch(batch) { $0 }
        try await store.holdRefusal(batch, errorCode: "invalid_feature")
        _ = try await store.deleteLocally(.day(day))
        let uploader = BackgroundBatchUploader(
            identifier: uploadIdentifier, configuration: .ephemeral, secureStore: InMemorySecureItemStore(),
            directory: database.directory.appendingPathComponent("uploads", isDirectory: true), now: clock.function)
        outbox = StoreOutbox(
            store: store, hub: hub, deviceID: outboxDeviceID, backoff: OutboxBackoff(initial: 5, maximum: 600),
            now: clock.function, sleep: RetryRecorder().sleep, fault: nil, uploader: uploader,
            deadlineSleep: DeadlineSleeper().sleep)
        UploadRigRegistry.stopAtTeardown(outbox)
    }
}

/// The store write the first attempt after a relaunch cannot make.
enum RefusalWrite: Sendable {
    case marks
    case state
}

/// Runs one statement over a second connection to the store's file.
private func execute(_ sql: String, at path: String) throws {
    var database: OpaquePointer?
    try #require(sqlite3_open(path, &database) == SQLITE_OK)
    defer { sqlite3_close(database) }
    sqlite3_busy_timeout(database, 5000)
    try #require(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK, "\(sql)")
}
