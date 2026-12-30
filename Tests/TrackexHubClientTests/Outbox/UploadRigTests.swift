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
