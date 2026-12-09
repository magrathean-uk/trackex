import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

@Suite("A background completion settled under managed recovery", .serialized)
struct OutboxManagedCompletionTests {
    /// F4: the batch went to the background session before the hub became recovery-managed. Its completion
    /// releases the handoff, and the flush that follows must not stop at "still uploading" with nothing scheduled.
    @Test func theManagedSettleContinuesTheFlushAfterTheCompletionIsSettled() async throws {
        let certificate = try StubCertificate.hub.get()
        let release = DispatchSemaphore(value: 0)
        let stub = try await TLSStub(certificate: certificate) { _ in
            _ = release.wait(timeout: .now() + 10)
            return .json(200, okReply)
        }
        let rig = try UploadRig(stub, pin: certificate.pin, deadlineSleep: { _ in })
        try await rig.commit(outboxTrack(from: 0, count: 2))

        await rig.outbox.flush()
        try await eventually("the task is with the uploader") { await rig.uploader.isUploading(1) }
        // The hub becomes recovery-managed while the task is out; its completion then settles under that.
        await rig.hub.setRecovery(.managed(.init(identity: "test-hub", generation: 1, revision: 5)))
        release.signal()

        try await eventually("the flush went on in the managed path after the completion settled") {
            try await rig.store.operations().allSatisfy { $0.state != .inFlight }
        }
    }
}
