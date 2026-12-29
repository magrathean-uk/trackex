import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// Parks the background-time grant until opened; `waitUntilEntered` returns once the send is parked there, or
/// the grant was opened without one.
private actor Grant {
    private(set) var wasEntered = false
    private var isOpen = false
    private var parked: [CheckedContinuation<Void, Never>] = []
    private var awaitingEntry: [CheckedContinuation<Void, Never>] = []

    func park() async {
        wasEntered = true
        awaitingEntry.forEach { $0.resume() }
        awaitingEntry = []
        if isOpen { return }
        await withCheckedContinuation { parked.append($0) }
    }

    func waitUntilEntered() async {
        if wasEntered || isOpen { return }
        await withCheckedContinuation { awaitingEntry.append($0) }
    }

    /// Resumes everything suspended here and parks nothing from now on.
    func open() {
        isOpen = true
        (parked + awaitingEntry).forEach { $0.resume() }
        parked = []
        awaitingEntry = []
    }
}

private let home = ZoneCircle(centre: Coordinate(latitude: outboxNorth(0), longitude: -30), radiusMetres: 100)

/// A batch counts as handed off only while a transport holds it (round 4 blockers 1 and 2): one fix, a zone saved
/// before any transport has it, and the fix never reaches the hub.
@Suite("Outbox: handoff only when a transport holds the batch", .serialized, .stopsUploadRigs)
struct OutboxHandoffTests {
    @Test func aZoneSavedWhileTheSendWaitsForBackgroundTimeKeepsTheFixFromTheHub() async throws {
        let clock = OutboxClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        let hub = ScriptedHub()
        let grant = Grant()
        let outbox = StoreOutbox(
            store: store, hub: hub, deviceID: outboxDeviceID, backoff: OutboxBackoff(initial: 5, maximum: 600),
            now: clock.function, sleep: RetryRecorder().sleep, fault: nil,
            runWithBackgroundTime: { body in
                await grant.park()
                try await body()
            })
        _ = try await store.pointSink.commit(outboxTrack(from: 0, count: 1), origin: .phone, endOfStream: true)

        // A flush that returns without asking for the grant ends the wait itself; the limit covers one that stalls.
        let flushing = Task {
            await outbox.flush()
            await grant.open()
        }
        let limit = Task {
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            Issue.record("timed out with the send parked or not yet at the grant")
            await grant.open()
        }
        defer { limit.cancel() }
        await grant.waitUntilEntered()
        #expect(await grant.wasEntered, "the flush never asked for background time")
        do {
            try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: home))
        } catch {
            await grant.open()
            await flushing.value
            throw error
        }
        await grant.open()
        await flushing.value
        #expect(await hub.stored.isEmpty)
        #expect(try await store.pendingPoints().isEmpty)
    }

    @Test func aBackgroundTaskThatEndsUnreachableReleasesTheFixToAZoneSavedDuringBackoff() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        let batch = try await rig.batchInFlight(count: 1)
        _ = try rig.store.withCurrentBatch(batch) { $0 }  // the background task's submission

        await rig.outbox.finishBackgroundUpload(batch, .lost)
        try await rig.store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: home))
        #expect(try await rig.store.pendingPoints().isEmpty)

        await rig.outbox.flush(trigger: .relaunch)
        #expect(stub.requests.isEmpty)
        #expect(await rig.hub.stored.isEmpty)
    }

    @Test func aFailedUnverifiedResendReleasesTheFixToAZoneSavedBeforeTheRetry() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        let batch = try await rig.batchInFlight(count: 1)
        _ = try rig.store.withCurrentBatch(batch) { $0 }
        await rig.hub.script(.fail(.unreachable))

        await rig.outbox.finishBackgroundUpload(batch, .unverified)
        try await rig.store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: home))
        #expect(try await rig.store.pendingPoints().isEmpty)
        #expect(await rig.hub.stored.isEmpty)
    }
}

/// An emptied batch is retired without the uploader, which cannot prepare a task without a pairing (round 4
/// pre-review).
@Suite("Outbox: an emptied batch while unpaired", .serialized, .stopsUploadRigs)
struct OutboxEmptiedBatchTests {
    @Test func anEmptiedBatchIsRetiredWithoutPreparingABackgroundTask() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        let batch = try await rig.batchInFlight(count: 1)
        let day = try #require(try await rig.store.batchPoints(batch).first?.day)
        _ = try await rig.store.deleteLocally(.day(day))
        try HubCredentialStore(secureStore: rig.secureStore).delete()

        await rig.outbox.flush(trigger: .relaunch)
        #expect(try await rig.store.operation(batch)?.state != .inFlight)
        #expect(stub.requests.isEmpty)
    }
}
