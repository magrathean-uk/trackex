import Foundation
import SQLite3
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// A second connection to the store's file: makes one kind of access fail, as a full or briefly locked disk does, and
/// reads the handoff marks.
private final class StoreFile {
    private var database: OpaquePointer?

    init(_ path: String) throws {
        try #require(sqlite3_open(path, &database) == SQLITE_OK)
        sqlite3_busy_timeout(database, 5000)
    }

    deinit { sqlite3_close(database) }

    /// Runs one statement and returns the first column of its rows.
    @discardableResult
    func run(_ sql: String) throws -> [Int64] {
        var statement: OpaquePointer?
        try #require(sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, "\(sql)")
        defer { sqlite3_finalize(statement) }
        var rows: [Int64] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(sqlite3_column_int64(statement, 0))
            case SQLITE_DONE: return rows
            default:
                Issue.record("\(sql): \(String(cString: sqlite3_errmsg(database)))")
                return rows
            }
        }
    }

    /// The batches the store takes for handed to a transport.
    func handedOff() throws -> [Int64] { try run("SELECT id FROM outbox_operation WHERE handed_off = 1 AND state = 'in_flight'") }

    /// The queue cannot be read, but the marks could still be written.
    func hideQueue() throws { try run("ALTER TABLE pending_upload RENAME TO pending_upload_away") }
    func showQueue() throws { try run("ALTER TABLE pending_upload_away RENAME TO pending_upload") }

    /// The marks cannot be written, but the queue can still be read.
    func refuseMarks() throws {
        try run("""
            CREATE TRIGGER refuse_marks BEFORE UPDATE OF handed_off ON outbox_operation
            BEGIN SELECT RAISE(ABORT, 'refused'); END
            """)
    }
    func allowMarks() throws { try run("DROP TRIGGER refuse_marks") }

    /// Setting a mark fails at once, or only when its transaction commits (a deferred foreign key).
    func refuseHandoff(atCommit: Bool) throws {
        guard atCommit else {
            try run("""
                CREATE TRIGGER refuse_handoff BEFORE UPDATE OF handed_off ON outbox_operation WHEN NEW.handed_off = 1
                BEGIN SELECT RAISE(ABORT, 'refused'); END
                """)
            return
        }
        try run("CREATE TABLE fail_parent (id INTEGER PRIMARY KEY)")
        try run("CREATE TABLE fail_child (parent INTEGER REFERENCES fail_parent(id) DEFERRABLE INITIALLY DEFERRED)")
        try run("""
            CREATE TRIGGER refuse_handoff AFTER UPDATE OF handed_off ON outbox_operation WHEN NEW.handed_off = 1
            BEGIN INSERT INTO fail_child VALUES (1); END
            """)
    }
    func allowHandoff() throws { try run("DROP TRIGGER refuse_handoff") }
}

private struct SettlingFailed: Error {}

private extension StoreOutbox {
    /// Puts a settling in place that is still running and fails after `delay`, so that callers can join it.
    func plantFailingSettlement(after delay: Duration) {
        handoffSettlement = Task {
            try? await Task.sleep(for: delay)
            throw SettlingFailed()
        }
    }
}

/// At the start of a process the outbox settles which batches in flight a transport still holds. When the store cannot
/// be read or written then, nothing is known: the settling is tried again before anything is handed off.
@Suite("Outbox: settling the handoffs of an earlier process", .serialized, .stopsUploadRigs)
struct OutboxHandoffSettlingTests {
    /// The new process's outbox over a store file whose one batch an earlier process had handed to a transport.
    private struct Relaunch {
        let database: OutboxDatabase
        let file: StoreFile
        let batch: Int64
        let rig: OutboxRig

        init() async throws {
            database = try OutboxDatabase()
            let store = try database.open()
            _ = try await store.pointSink.commit(outboxTrack(from: 0, count: 1), origin: .phone, endOfStream: true)
            batch = try #require(try await store.formBatch()).id
            try await store.markInFlight(batch)
            _ = try store.withCurrentBatch(batch) { $0 }
            file = try StoreFile(database.path)
            #expect(try file.handedOff() == [batch])
            rig = try OutboxRig(store: store)
        }

        /// An outbox with a background session in place of the rig's.
        func outbox(_ uploader: BackgroundBatchUploader, sendsInProcess: Bool = true) -> StoreOutbox {
            let outbox = StoreOutbox(
                store: rig.store, hub: rig.hub, deviceID: outboxDeviceID, backoff: OutboxBackoff(initial: 5, maximum: 600),
                now: rig.clock.function, sleep: rig.retries.sleep, fault: nil, uploader: uploader,
                sendsInProcess: { sendsInProcess })
            UploadRigRegistry.stopAtTeardown(outbox)
            return outbox
        }

        func uploader(_ secureStore: InMemorySecureItemStore) -> BackgroundBatchUploader {
            let uploader = BackgroundBatchUploader(
                identifier: "trackex-handoff-settling", configuration: .ephemeral, secureStore: secureStore,
                directory: database.directory.appendingPathComponent("uploads", isDirectory: true))
            UploadRigRegistry.stopAtTeardown(uploader)
            return uploader
        }
    }

    @Test func aQueueThatCannotBeReadIsNotTakenForAnEmptyOne() async throws {
        let start = try await Relaunch()
        let outbox = start.outbox(start.uploader(InMemorySecureItemStore()))
        try start.file.hideQueue()
        await outbox.flush()
        #expect(try start.file.handedOff() == [start.batch], "nothing was learned about the earlier transport")
        #expect(await outbox.failures == 1)

        try start.file.showQueue()
        await outbox.flush(trigger: .relaunch)
        #expect(await start.rig.hub.calls == [.ingest(1)])
        #expect(try await start.rig.store.pendingPoints().isEmpty)
    }

    /// The same with a background task that still holds the batch: its mark survives the failed read, and the retry
    /// neither clears it nor sends the batch a second time.
    @Test func aLiveTaskKeepsItsBatchThroughAFailedRead() async throws {
        let certificate = try StubCertificate.hub.get()
        let reply = DispatchSemaphore(value: 0)
        defer { reply.signal() }
        let stub = try await TLSStub(certificate: certificate) { _ in
            // One signal frees one request: the limit ends any other.
            _ = reply.wait(timeout: .now() + 30)
            return .json(200, okReply)
        }
        let start = try await Relaunch()
        let secureStore = InMemorySecureItemStore()
        try HubCredentialStore(secureStore: secureStore).save(HubDeviceCredential(
            hubURL: stub.url, tlsPin: certificate.pin, deviceID: UUID(), bearer: stubBearer,
            expiresAt: Date().addingTimeInterval(86_400)))
        let uploader = start.uploader(secureStore)
        try uploader.start(
            try await uploader.prepare(start.batch), operation: start.batch, points: outboxTrack(from: 0, count: 1),
            identity: UploadIdentity(install: outboxDeviceID))
        #expect(await uploader.isUploading(start.batch))

        let outbox = start.outbox(uploader, sendsInProcess: false)
        try start.file.hideQueue()
        await outbox.flush()
        #expect(await outbox.failures == 1)
        #expect(try start.file.handedOff() == [start.batch])
        try start.file.showQueue()
        await outbox.flush(trigger: .relaunch)
        #expect(await outbox.failures == 0, "the flush settled the marks and waits for the task")
        #expect(try start.file.handedOff() == [start.batch])
        #expect(await start.rig.hub.calls.isEmpty)
        #expect(try await start.rig.store.operation(start.batch)?.state == .inFlight)
        await outbox.stop()
    }

    @Test func marksThatCannotBeWrittenAreSettledByTheNextFlush() async throws {
        let start = try await Relaunch()
        try start.file.refuseMarks()
        await start.rig.outbox.flush()
        #expect(await start.rig.hub.calls.isEmpty)
        #expect(await start.rig.outbox.failures == 1)
        #expect(try await start.rig.store.pendingPoints().count == 1)
        await #expect(throws: (any Error).self) { try await start.rig.outbox.settledHandoffs() }

        try start.file.allowMarks()
        try await start.rig.outbox.settledHandoffs()
        #expect(try start.file.handedOff().isEmpty)
        await start.rig.outbox.flush(trigger: .relaunch)
        #expect(await start.rig.hub.calls == [.ingest(1)])
    }

    @Test func callersThatComeTogetherShareOneSettling() async throws {
        let start = try await Relaunch()
        try start.file.run("CREATE TABLE settled (id INTEGER)")
        try start.file.run("""
            CREATE TRIGGER count_settled AFTER UPDATE OF handed_off ON outbox_operation WHEN NEW.handed_off = 0
            BEGIN INSERT INTO settled VALUES (NEW.id); END
            """)
        let outbox = start.rig.outbox
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { try await outbox.settledHandoffs() } }
            try await group.waitForAll()
        }
        try await outbox.settledHandoffs()
        #expect(try start.file.run("SELECT id FROM settled") == [start.batch])
    }

    /// A flush and a background completion that share a failed attempt back off once, not twice.
    @Test func aSharedFailureBacksOffOnce() async throws {
        let start = try await Relaunch()
        let outbox = start.rig.outbox, batch = start.batch
        await outbox.plantFailingSettlement(after: .milliseconds(300))
        async let flushed: Void = outbox.flush()
        async let completed: Void = outbox.finishBackgroundUpload(batch, .unverified)
        _ = await (flushed, completed)
        #expect(await start.rig.outbox.failures == 1)
        #expect(await start.rig.hub.calls.isEmpty)
        await outbox.flush(trigger: .relaunch)
        #expect(await start.rig.hub.calls == [.ingest(1)])
        #expect(try await start.rig.store.pendingPoints().isEmpty)
    }

    /// An unverified reply sends the batch again itself, so it waits for the marks like every other send.
    @Test func anUnverifiedReplySendsNothingBeforeTheMarksAreSettled() async throws {
        let start = try await Relaunch()
        try start.file.refuseMarks()
        await start.rig.outbox.finishBackgroundUpload(start.batch, .unverified)
        #expect(await start.rig.hub.calls.isEmpty)
        #expect(await start.rig.outbox.failures == 1)
        try start.file.allowMarks()
        await start.rig.outbox.flush(trigger: .relaunch)
        #expect(await start.rig.hub.calls == [.ingest(1)])
    }

    /// A refusal is counted even then, or the same body could reach the hub more often than allowed.
    @Test func anUnverifiedRefusalStillCountsWhenTheMarksCannotBeSettled() async throws {
        let start = try await Relaunch()
        try start.file.refuseMarks()
        await start.rig.outbox.finishBackgroundUpload(start.batch, .unverifiedRefusal)
        #expect(try start.file.run("SELECT unverified_count FROM outbox_operation") == [1])
        #expect(await start.rig.hub.calls.isEmpty)
        #expect(await start.rig.outbox.failures == 1)
    }

    /// The hub refused the batch in process while its task was still out, and that task then ended with no reply: the hub
    /// may still finish the request, so the refusal waits for a relaunch, also when the marks could not be settled.
    @Test func aLostTaskOfARefusedBatchStillWaitsForARelaunch() async throws {
        let start = try await Relaunch()
        try await start.rig.store.holdRefusal(start.batch, errorCode: "invalid_point")
        let outbox = start.outbox(start.uploader(InMemorySecureItemStore()))
        try start.file.refuseMarks()
        await outbox.finishBackgroundUpload(start.batch, .lost)
        try start.file.allowMarks()
        await outbox.flush(trigger: .relaunch)
        #expect(try await start.rig.store.operation(start.batch)?.state == .inFlight)
        #expect(await start.rig.hub.calls.isEmpty)
    }

    /// The hub confirmed the batch, so it is not sent again only because the marks could not be written first.
    @Test func aConfirmedUploadIsRecordedAlthoughTheMarksCannotBeSettled() async throws {
        let start = try await Relaunch()
        try start.file.refuseMarks()
        await start.rig.outbox.finishBackgroundUpload(start.batch, .acknowledged)
        #expect(try await start.rig.store.pendingPoints().isEmpty)
        #expect(await start.rig.hub.calls.isEmpty)
    }

    @Test func anUploadThatWasLostMeanwhileIsSentOnceAfterTheMarksAreSettled() async throws {
        let start = try await Relaunch()
        try start.file.refuseMarks()
        await start.rig.outbox.finishBackgroundUpload(start.batch, .lost)
        #expect(await start.rig.hub.calls.isEmpty)
        #expect(await start.rig.outbox.failures == 1)
        try start.file.allowMarks()
        await start.rig.outbox.flush(trigger: .relaunch)
        #expect(await start.rig.hub.calls == [.ingest(1)])
        #expect(try await start.rig.store.pendingPoints().isEmpty)
    }

    @Test func aStoppedOutboxSettlesNothing() async throws {
        let start = try await Relaunch()
        await start.rig.outbox.stop()
        await #expect(throws: CancellationError.self) { try await start.rig.outbox.settledHandoffs() }
        await start.rig.outbox.flush(trigger: .relaunch)
        await start.rig.outbox.finishBackgroundUpload(start.batch, .lost)
        #expect(try start.file.handedOff() == [start.batch])
        #expect(await start.rig.hub.calls.isEmpty)
        #expect(await start.rig.outbox.failures == 0)
    }

    @Test(arguments: [false, true], [false, true])
    func nothingIsSentWhenTheHandoffDoesNotCommit(atCommit: Bool, inProcess: Bool) async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let start = try await Relaunch()
        let secureStore = InMemorySecureItemStore()
        try HubCredentialStore(secureStore: secureStore).save(HubDeviceCredential(
            hubURL: stub.url, tlsPin: certificate.pin, deviceID: UUID(), bearer: stubBearer,
            expiresAt: Date().addingTimeInterval(86_400)))
        let uploader = start.uploader(secureStore)
        let outbox = start.outbox(uploader, sendsInProcess: inProcess)
        try start.file.refuseHandoff(atCommit: atCommit)

        await outbox.flush()
        #expect(await start.rig.hub.calls.isEmpty)
        #expect(await !uploader.isUploading(start.batch))
        #expect(stub.requests.isEmpty)
        #expect(await outbox.failures == 1)

        try start.file.allowHandoff()
        await outbox.flush(trigger: .relaunch)
        try await eventually("sent once it commits") { try await start.rig.store.pendingPoints().isEmpty }
        await outbox.stop()
    }
}
