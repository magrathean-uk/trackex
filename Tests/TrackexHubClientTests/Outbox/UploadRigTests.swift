import Foundation
import Testing
@testable import TrackexHubClient
import TrackexStore

/// The rigs built during one test, and the outboxes and uploaders it built by hand over a background session, so
/// those sessions are invalidated when it ends: a session keeps its delegate, the uploader, until then.
final class UploadRigRegistry: @unchecked Sendable {
    @TaskLocal static var current: UploadRigRegistry?

    private let lock = NSLock()
    private var rigs: [UploadRig] = []
    private var outboxes: [StoreOutbox] = []
    private var uploaders: [BackgroundBatchUploader] = []

    func add(_ rig: UploadRig) { lock.withLock { rigs.append(rig) } }

    static func stopAtTeardown(_ outbox: StoreOutbox, sourceLocation: SourceLocation = #_sourceLocation) {
        guard let registry = current else { return recordMissingTeardown(sourceLocation) }
        registry.lock.withLock { registry.outboxes.append(outbox) }
    }

    static func stopAtTeardown(_ uploader: BackgroundBatchUploader, sourceLocation: SourceLocation = #_sourceLocation) {
        guard let registry = current else { return recordMissingTeardown(sourceLocation) }
        registry.lock.withLock { registry.uploaders.append(uploader) }
    }

    private static func recordMissingTeardown(_ sourceLocation: SourceLocation) {
        Issue.record("The suite needs .stopsUploadRigs", sourceLocation: sourceLocation)
    }

    fileprivate func stopAll() async {
        let taken = lock.withLock {
            defer { (rigs, outboxes, uploaders) = ([], [], []) }
            return (rigs: rigs, outboxes: outboxes, uploaders: uploaders)
        }
        for rig in taken.rigs {
            await rig.hub.release()
            await rig.outbox.stop()
        }
        for outbox in taken.outboxes { await outbox.stop() }
        for uploader in taken.uploaders { await uploader.stop() }
    }
}

/// Runs `body`, then stops everything it registered, also when it throws. The body's own `defer`s have opened
/// its gates by then.
func withUploadRigTeardown(_ body: @Sendable () async throws -> Void) async throws {
    let registry = UploadRigRegistry()
    do {
        try await UploadRigRegistry.$current.withValue(registry) { try await body() }
    } catch {
        await registry.stopAll()
        throw error
    }
    await registry.stopAll()
}

struct UploadRigTeardown: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?,
                      performing function: @Sendable () async throws -> Void) async throws {
        try await withUploadRigTeardown(function)
    }
}

extension Trait where Self == UploadRigTeardown {
    static var stopsUploadRigs: Self { UploadRigTeardown() }
}

/// What a test keeps of a rig after its teardown: the database, so its directory outlives the check, and weak
/// references to what the session kept alive.
private final class TeardownProbe: @unchecked Sendable {
    var database: OutboxDatabase?
    var bodies: URL?
    weak var uploader: BackgroundBatchUploader?
    weak var outbox: StoreOutbox?
    var byHand: StoreOutbox?

    func watch(_ rig: UploadRig) {
        database = rig.database
        bodies = rig.bodies
        uploader = rig.uploader
        outbox = rig.outbox
    }

    var leftoverBodies: [String] {
        bodies.flatMap { try? FileManager.default.contentsOfDirectory(atPath: $0.path) } ?? []
    }
}

private struct TestFailed: Error {}

@Suite("UploadRig teardown", .serialized)
struct UploadRigTeardownTests {
    @Test func repeatedRunsInvalidateTheSessionAndRemoveTheBodies() async throws {
        let certificate = try StubCertificate.hub.get()
        for _ in 0..<5 {
            let gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }
            let stub = try await TLSStub(certificate: certificate) { _ in
                gate.wait()
                return .json(200, okReply)
            }
            let probe = TeardownProbe()
            try await withUploadRigTeardown {
                let rig = try UploadRig(stub, pin: certificate.pin)
                probe.watch(rig)
                try await rig.commit(outboxTrack(from: 0, count: 1))
                await rig.outbox.flush()
                try await eventually("the upload reached the hub") { stub.requests.count == 1 }
                #expect(probe.leftoverBodies.count == 1)
            }
            #expect(probe.leftoverBodies.isEmpty)
            try await eventually("the invalidated session let the uploader go") { probe.uploader == nil }
            try await eventually("the outbox is released") { probe.outbox == nil }
        }
    }

    /// A suite without the trait must fail, not leak its sessions.
    @Test func aRigBuiltOutsideATeardownFails() {
        withKnownIssue { _ = try UploadRig.withoutStub() }
    }

    @Test func aThrowingBodyIsTornDownToo() async throws {
        let probe = TeardownProbe()
        await #expect(throws: TestFailed.self) {
            try await withUploadRigTeardown {
                let rig = try UploadRig.withoutStub()
                probe.watch(rig)
                await rig.outbox.flush()  // attaches the uploader, which opens its session
                probe.byHand = StoreOutbox(store: rig.store, hub: rig.hub, deviceID: outboxDeviceID)
                UploadRigRegistry.stopAtTeardown(try #require(probe.byHand))
                throw TestFailed()
            }
        }
        try await eventually("the invalidated session let the uploader go") { probe.uploader == nil }
        try await eventually("the outbox is released") { probe.outbox == nil }
        #expect(await probe.byHand?.stopped == true, "an outbox built by hand is stopped too")
    }
}
