import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// Stands for a body with positions in it; only its presence and length matter.
private let orphanBody = Data(#"{"locations":["synthetic"]}"#.utf8)

private func write(_ name: String, in rig: UploadRig) throws {
    try FileManager.default.createDirectory(at: rig.bodies, withIntermediateDirectories: true)
    try orphanBody.write(to: rig.bodies.appendingPathComponent(name))
}

private func contents(_ name: String, in rig: UploadRig) throws -> Data {
    try Data(contentsOf: rig.bodies.appendingPathComponent(name))
}

@Suite("Outbox: what is left of a body while a result is owed", .serialized, .stopsUploadRigs)
struct OutboxCompletionEvidenceTests {
    @Test func theSweepEmptiesARefusedBatchsOrphanAndLeavesALiveBodyAsItIs() async throws {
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
        let live = try #require(rig.leftoverBodies.first)
        let submitted = try contents(live, in: rig)
        try #require(!submitted.isEmpty)
        for name in ["batch-2-a.json", "batch-21-a.json"] { try write(name, in: rig) }

        // Batches not known: the unused bodies are emptied and keep their names.
        await rig.uploader.attach(keeping: nil) { _, _ in }
        #expect(rig.leftoverBodies.count == 3)
        #expect(try contents("batch-2-a.json", in: rig).isEmpty)
        #expect(try contents("batch-21-a.json", in: rig).isEmpty)
        #expect(try contents(live, in: rig) == submitted)

        // Batch 1 is refused and its task is live; batch 2 is refused with no task.
        await rig.uploader.attach(keeping: [1, 2]) { _, _ in }
        #expect(rig.leftoverBodies == ["batch-2-a.json", live].sorted(), "batch 21 is not batch 2")
        #expect(try contents("batch-2-a.json", in: rig).isEmpty)
        #expect(try contents(live, in: rig) == submitted)
        #expect(rig.uploader.awaitsCompletion(2), "the empty file is still the evidence")
    }

    /// The task leaves the inventory while the process runs, after the sweep.
    @Test func aPassEmptiesTheBodyOfARefusedBatchWhoseTaskIsNoLongerListed() async throws {
        let rig = try UploadRig.withoutStub()
        let batch = try await rig.batchInFlight(count: 1)
        _ = try rig.store.withCurrentBatch(batch) { $0 }
        try await rig.store.holdRefusal(batch, errorCode: "invalid_feature")
        let name = "batch-\(batch)-a.json"
        try write(name, in: rig)
        #expect(try await rig.store.refusedBatchesInFlight() == [batch])

        await rig.outbox.flush()
        #expect(try await rig.store.operation(batch)?.state == .inFlight)
        #expect(rig.leftoverBodies == [name])
        #expect(try contents(name, in: rig).isEmpty)

        rig.clock.advance(PhoneStore.landingWindow)
        await rig.outbox.flush()
        #expect(try await rig.store.operation(batch)?.state == .quarantined)
        #expect(rig.leftoverBodies.isEmpty)
        #expect(try await rig.store.refusedBatchesInFlight().isEmpty)
    }

    /// A process that ends here has the result nowhere, so the empty file has to outlive it.
    @Test func aCompletedTasksBodyStaysEmptyUntilItsResultIsSettled() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let reachedSettlement = Mutex(false)
        let (hold, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let rig = try UploadRig(stub, pin: certificate.pin, fault: { step in
            guard case .replied = step else { return }
            reachedSettlement.withLock { $0 = true }
            for await _ in hold {}
        })
        try await rig.commit(outboxTrack(from: 0, count: 2))

        await rig.outbox.flush()
        try await eventually("the reply is being settled") { reachedSettlement.withLock { $0 } }
        #expect(try await rig.store.operation(1)?.state == .inFlight)
        let name = try #require(rig.leftoverBodies.first)
        #expect(try contents(name, in: rig).isEmpty)

        release.finish()
        try await eventually("acknowledged") { try await rig.store.pendingPoints().isEmpty }
        try await eventually("the evidence removed") { rig.leftoverBodies.isEmpty }
    }
}
