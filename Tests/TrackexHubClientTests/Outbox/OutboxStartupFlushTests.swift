import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

@Suite("Outbox startup flushes against the uploader's sweep", .serialized, .stopsUploadRigs)
struct OutboxStartupFlushTests {
    /// Two flushes overlap while the uploader has read its session inventory but not yet swept unused bodies.
    /// The second must wait for the sweep: a body it made meanwhile is not in the inventory and would be removed.
    @Test func anOverlappingFlushWaitsForTheSweepBeforeItCreatesABody() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        let reached = Mutex(false)
        let (open, openSignal) = AsyncStream.makeStream(of: Void.self)
        rig.uploader.afterInventory = {
            reached.withLock { $0 = true }
            for await _ in open { break }
        }
        defer { openSignal.yield() }
        try await rig.commit(outboxTrack(from: 0, count: 2))

        let outbox = rig.outbox
        let first = Task { await outbox.flush() }
        // Bounded, so a flush that never reaches the sweep fails the test and still tears the rig down.
        try await eventually("the inventory was read") { reached.withLock { $0 } }
        try #require(reached.withLock { $0 })
        let second = Task { await outbox.flush(trigger: .relaunch) }
        // The second flush has begun (it logs before it attaches); give it a bounded window to go wrong.
        try await eventually("second flush requested") { rig.log.names.filter { $0 == "flush_requested" }.count == 2 }
        for _ in 0..<50 where !rig.log.names.contains("batch_formed") {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!rig.log.names.contains("batch_formed"), "a batch was formed before the sweep finished")

        openSignal.yield()
        await first.value
        await second.value
        try await eventually("batch acknowledged") { try await rig.store.pendingPoints().isEmpty }
        #expect(stub.requests.count == 1)
        try await eventually("request bodies removed") { rig.leftoverBodies.isEmpty }
    }
}
