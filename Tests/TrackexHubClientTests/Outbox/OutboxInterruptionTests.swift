import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// A rescue acknowledges its batch and then cancels the old task. A process that dies in between, or before the
/// task's landing window is stored, must not let a later delete overtake that task.
@Suite("Outbox: a rescue interrupted before its landing window", .serialized, .stopsUploadRigs)
struct OutboxInterruptionTests {
    enum Boundary: CaseIterable { case acknowledged, cancelled }

    @Test(arguments: Boundary.allCases, [true, false])
    func theDeleteWaitsUntilTheOldTaskIsCancelledAndCannotLand(_ boundary: Boundary, taskPresent: Bool) async throws {
        let certificate = try StubCertificate.hub.get()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stub = try await TLSStub(certificate: certificate) { _ in
            gate.wait()
            return .json(200, okReply)
        }
        let died = Mutex(false)
        let rig = try UploadRig(stub, pin: certificate.pin, fault: { step in
            switch (boundary, step) {
            case (.acknowledged, .rescueAcknowledged), (.cancelled, .rescueCancelled):
                died.withLock { $0 = true }
                throw SimulatedCrash()
            default: break
            }
        })
        try await rig.commit(outboxTrack(from: 0, count: 2))
        await rig.outbox.flush()
        try await eventually("the upload reached the hub") { stub.requests.count == 1 }
        let deletions = OutboxDeletionCoordinator(store: rig.store, outbox: rig.outbox, flushOnDelete: false)
        let delete = try await deletions.delete(.day(outboxDay1)).id.rawValue
        rig.clock.advance(StoreOutbox.staleUploadAge + 1)
        await rig.outbox.flush()
        try #require(died.withLock { $0 })
        #expect(try await rig.store.operation(1)?.state == .acknowledged)
        rig.clock.advance(PhoneStore.landingWindow * 2)
        #expect(try await rig.store.landingDeadline(beforeDelete: delete) != nil, "no window has started yet")

        // A new process: with the old session's task still there, or gone.
        let uploader = taskPresent ? rig.uploader : BackgroundBatchUploader(
            identifier: "trackex-interrupted-rescue", configuration: .ephemeral, secureStore: rig.secureStore,
            directory: rig.bodies, now: rig.clock.function)
        let relaunched = StoreOutbox(
            store: rig.store, hub: rig.hub, deviceID: outboxDeviceID, backoff: OutboxBackoff(initial: 5, maximum: 600),
            now: rig.clock.function, sleep: rig.retries.sleep, fault: nil, uploader: uploader)
        UploadRigRegistry.stopAtTeardown(relaunched)
        await relaunched.flush(trigger: .relaunch)

        #expect(try await rig.store.pendingCancellations().isEmpty)
        try await eventually("the old task is cancelled") { await !uploader.isUploading(1) }
        #expect(await rig.hub.calls == [.ingest(2)], "the delete waits")
        #expect(try await rig.store.landingDeadline(beforeDelete: delete)
                == rig.clock.now.addingTimeInterval(PhoneStore.landingWindow))
        rig.clock.advance(PhoneStore.landingWindow)
        await relaunched.flush()
        #expect(await rig.hub.calls == [.ingest(2), .deleteDay(outboxDay1)])
        #expect(await rig.hub.stored.isEmpty)
        await relaunched.stop()
    }
}
