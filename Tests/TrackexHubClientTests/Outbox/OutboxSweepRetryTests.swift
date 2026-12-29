import Foundation
import SQLite3
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// Stands for a body with positions in it; only its presence and length matter.
private let oldBody = Data(#"{"locations":["synthetic"]}"#.utf8)

/// A rig over a store file, so that a second connection can make the store's outbox reads fail for a while.
private struct FileStoreRig {
    let database: OutboxDatabase
    let store: PhoneStore
    let hub = ScriptedHub()
    let clock = OutboxClock()
    let retries = RetryRecorder()
    let log = TransferLog()
    let uploader: BackgroundBatchUploader
    let outbox: StoreOutbox

    var bodies: URL { database.directory.appendingPathComponent("uploads", isDirectory: true) }

    init(hubURL: URL = URL(string: "https://127.0.0.1:9")!, pin: String = String(repeating: "0", count: 64)) throws {
        database = try OutboxDatabase()
        store = try PhoneStore(path: database.path, clock: clock.function)
        let secureStore = InMemorySecureItemStore()
        try HubCredentialStore(secureStore: secureStore).save(HubDeviceCredential(
            hubURL: hubURL, tlsPin: pin, deviceID: UUID(), bearer: stubBearer,
            expiresAt: Date().addingTimeInterval(86_400)))
        uploader = BackgroundBatchUploader(
            identifier: uploadIdentifier, configuration: .ephemeral, secureStore: secureStore,
            directory: database.directory.appendingPathComponent("uploads", isDirectory: true), diagnostics: log,
            now: clock.function)
        outbox = StoreOutbox(
            store: store, hub: hub, deviceID: outboxDeviceID, backoff: OutboxBackoff(initial: 5, maximum: 600),
            now: clock.function, sleep: retries.sleep, fault: nil, uploader: uploader, diagnostics: log,
            deadlineSleep: DeadlineSleeper().sleep, sendsInProcess: { false })
        UploadRigRegistry.stopAtTeardown(outbox)
    }

    /// Renames the outbox table away or back, as another connection.
    func hideOutbox(_ hidden: Bool) throws {
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        try #require(sqlite3_open(database.path, &connection) == SQLITE_OK)
        sqlite3_busy_timeout(connection, 5000)
        let names = ["outbox_operation", "outbox_operation_away"]
        let sql = "ALTER TABLE \(names[hidden ? 0 : 1]) RENAME TO \(names[hidden ? 1 : 0])"
        try #require(sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK, "\(sql)")
    }

    func write(_ name: String) throws {
        try FileManager.default.createDirectory(at: bodies, withIntermediateDirectories: true)
        try oldBody.write(to: bodies.appendingPathComponent(name))
    }

    func contents(_ name: String) throws -> Data {
        try Data(contentsOf: bodies.appendingPathComponent(name))
    }

    var names: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: bodies.path)) ?? []).sorted()
    }

    /// The first flush of the process, with the store's outbox unreadable.
    func failedFirstFlush() async throws {
        try hideOutbox(true)
        await outbox.flush()
        try hideOutbox(false)
        clock.advance(600)
    }
}

@Suite("Outbox: a sweep of unused bodies that could not finish", .serialized, .stopsUploadRigs)
struct OutboxSweepRetryTests {
    /// One failed read of the refused batches, then recovery in the same process.
    @Test func theNextFlushSortsTheBodiesAfterAFailedRead() async throws {
        let rig = try FileStoreRig()
        _ = try await rig.store.pointSink.commit(outboxTrack(from: 0, count: 1), origin: .phone, endOfStream: true)
        let batch = try #require(try await rig.store.formBatch()).id
        try await rig.store.markInFlight(batch)
        _ = try rig.store.withCurrentBatch(batch) { $0 }
        try await rig.store.holdRefusal(batch, errorCode: "invalid_feature")
        let marker = "batch-\(batch)-a.json"
        try rig.write(marker)
        try rig.write("batch-99-a.json")

        try await rig.failedFirstFlush()
        #expect(rig.names == [marker, "batch-99-a.json"].sorted(), "unclassified bodies keep their names")
        #expect(try rig.names.allSatisfy { try rig.contents($0).isEmpty }, "and none of their points")

        await rig.outbox.flush()
        #expect(rig.names == [marker])
        #expect(try rig.contents(marker).isEmpty)
        #expect(try await rig.store.operation(batch)?.state == .inFlight, "the marker still delays the refusal")

        // The late result still decides.
        await rig.outbox.finishBackgroundUpload(batch, .acknowledged)
        #expect(try await rig.store.operation(batch)?.state == .acknowledged)
        #expect(await rig.hub.calls.isEmpty)
    }

    @Test func theRetryLeavesALiveBodyAndALaterFileAndRunsNoMoreOnceDone() async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            return .json(200, okReply)
        }
        let rig = try FileStoreRig(hubURL: stub.url, pin: certificate.pin)
        try await rig.failedFirstFlush()

        _ = try await rig.store.pointSink.commit(outboxTrack(from: 0, count: 1), origin: .phone, endOfStream: true)
        let batch = try #require(try await rig.store.formBatch()).id
        try await rig.store.markInFlight(batch)
        _ = try rig.store.withCurrentBatch(batch) { $0 }
        try rig.uploader.start(
            try await rig.uploader.prepare(batch), operation: batch, points: outboxTrack(from: 0, count: 1),
            identity: UploadIdentity(install: outboxDeviceID))
        try await eventually("the upload reached the hub") { stub.requests.count == 1 }
        let live = try #require(rig.names.first)
        let submitted = try rig.contents(live)
        try #require(!submitted.isEmpty)
        try rig.write("batch-99-a.json")
        let bodies = rig.bodies
        rig.uploader.afterInventory = {
            try? oldBody.write(to: bodies.appendingPathComponent("batch-99-late.json"))
        }

        await rig.outbox.flush()
        #expect(rig.names == [live, "batch-99-late.json"].sorted())
        #expect(try rig.contents(live) == submitted)
        #expect(try rig.contents("batch-99-late.json") == oldBody, "it was not in the list the sweep used")

        rig.uploader.afterInventory = nil
        try rig.write("batch-98-a.json")
        await rig.outbox.flush()
        #expect(try rig.contents("batch-98-a.json") == oldBody, "a finished sweep is not repeated")
        #expect(stub.requests.count == 1)
    }

    @Test func anOverlappingFlushSendsNothingUntilTheRetryHasFinished() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try FileStoreRig(hubURL: stub.url, pin: certificate.pin)
        try await rig.failedFirstFlush()
        _ = try await rig.store.pointSink.commit(outboxTrack(from: 0, count: 2), origin: .phone, endOfStream: true)
        try rig.write("batch-99-a.json")
        let reached = Mutex(0)
        let (open, openSignal) = AsyncStream.makeStream(of: Void.self)
        defer { openSignal.yield() }
        rig.uploader.afterInventory = {
            reached.withLock { $0 += 1 }
            for await _ in open { break }
        }

        let outbox = rig.outbox
        let first = Task { await outbox.flush() }
        try await eventually("the retry read the inventory") { reached.withLock { $0 } == 1 }
        try #require(reached.withLock { $0 } == 1)
        let second = Task { await outbox.flush(trigger: .relaunch) }
        try await eventually("second flush requested") { rig.log.names.filter { $0 == "flush_requested" }.count == 3 }
        for _ in 0..<50 where !rig.log.names.contains("batch_formed") {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!rig.log.names.contains("batch_formed"), "a batch was formed while bodies were being sorted")

        openSignal.yield()
        await first.value
        await second.value
        try await eventually("batch acknowledged") { try await rig.store.pendingPoints().isEmpty }
        #expect(stub.requests.count == 1)
        #expect(reached.withLock { $0 } == 1)
        try await eventually("request bodies removed") { rig.names.isEmpty }
    }

    /// The folder cannot be listed: nothing is known, so the sweep is still owed.
    @Test func aFolderThatCannotBeListedIsSweptByALaterFlush() async throws {
        let rig = try FileStoreRig()
        try rig.write("batch-99-a.json")
        let path = rig.bodies.path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path) }

        await rig.outbox.flush()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        #expect(try rig.contents("batch-99-a.json") == oldBody)
        await rig.outbox.flush()
        #expect(rig.names.isEmpty)
    }
}
