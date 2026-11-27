import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// #210, #219, #220: the queue belongs to the hub it was recorded for, by certificate pin. The same hub paired again
/// continues it; a different hub holds it until the owner sends the waiting points there or discards them, and the
/// earlier hub's queued deletes are dropped either way.
@Suite struct OutboxHubBindingTests {
    private let hubA = String(repeating: "a", count: 64)
    private let hubB = String(repeating: "b", count: 64)
    private let day1Points = outboxTrack(from: 0, count: 3)
    private let day2Points = outboxTrack(from: 86_400, count: 2, startMetres: 3000)
    private let laterPoints = outboxTrack(from: 2 * 86_400, count: 2, startMetres: 6000)

    @Test func aNewCredentialForTheSameHubContinuesTheQueue() async throws {
        let rig = try OutboxRig()
        await rig.hub.pair(pin: hubA)
        try await rig.commit(day1Points)
        await rig.hub.script(.fail(.unauthorized))
        await rig.outbox.flush()
        // Paired again with the same hub: a new bearer, the same certificate.
        await rig.hub.pair(pin: hubA)
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.calls == [.ingest(3), .ingest(3)])
        #expect(try await rig.store.pendingPoints().isEmpty)
        #expect(await rig.outbox.previousHubWork() == nil)
    }

    /// Queued work for hub A: day 1 and 2 points not yet acknowledged, and a delete of day 2.
    private func queueForHubA() async throws -> OutboxRig {
        let rig = try OutboxRig()
        await rig.hub.pair(pin: hubA)
        try await rig.commit(day1Points + day2Points)
        await rig.hub.script(.fail(.unreachable))
        await rig.outbox.flush()
        _ = try await rig.coordinator().delete(.day(outboxDay2))
        await rig.hub.pair(pin: hubB)
        await rig.outbox.flush(trigger: .relaunch)
        return rig
    }

    @Test func aDifferentHubHoldsTheQueueUntilTheOwnerChooses() async throws {
        let rig = try await queueForHubA()
        #expect(await rig.hub.calls == [.ingest(5)], "nothing goes to hub B")
        #expect(await rig.outbox.previousHubWork() == PreviousHubWork(points: 3, deletes: 1))
        // Points recorded after the new pairing wait with the queue.
        try await rig.commit(laterPoints)
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.calls == [.ingest(5)])
    }

    @Test func sendingMovesTheWaitingPointsAndDropsTheDeletes() async throws {
        let rig = try await queueForHubA()
        try await rig.commit(laterPoints)
        let deletions = rig.coordinator()
        try await rig.outbox.resolvePreviousHub(send: true)
        #expect(await rig.hub.calls == [.ingest(5), .ingest(3), .ingest(2)], "day 1, then the later points; no delete")
        #expect(await rig.hub.stored.count == 5)
        #expect(try await deletions.pending().isEmpty)
        #expect(try await rig.store.pendingPoints().isEmpty)
        #expect(await rig.outbox.previousHubWork() == nil)
    }

    @Test func discardingDropsOnlyTheEarlierHubsWork() async throws {
        let rig = try await queueForHubA()
        try await rig.commit(laterPoints)
        try await rig.outbox.resolvePreviousHub(send: false)
        #expect(await rig.hub.calls == [.ingest(5), .ingest(2)], "only the points recorded after the new pairing")
        #expect(Set(await rig.hub.stored.values.map(\.timestamp)) == Set(laterPoints.map(\.timestamp)))
        #expect(try await rig.coordinator().pending().isEmpty)
        #expect(try await rig.outbox.status().pendingPoints == 0)
    }

    @Test func aReplyAfterTheHubChangedSettlesNothing() async throws {
        let rig = try OutboxRig()
        await rig.hub.pair(pin: hubA)
        try await rig.commit(day1Points)
        await rig.hub.hold()
        let flush = Task { await rig.outbox.flush() }
        await rig.hub.waitUntilHeld()
        await rig.hub.pair(pin: hubB)
        await rig.hub.release()
        await flush.value
        let batch = try #require(try await rig.store.operations().first)
        #expect(batch.state == .inFlight, "hub A's reply does not acknowledge it once hub B is paired")
        #expect(try await rig.store.pendingPoints().count == 3)
        #expect(await rig.outbox.previousHubWork() == PreviousHubWork(points: 3, deletes: 0))
    }

    /// The binding is checked before every send, not once per drain: a hub paired while the drain runs gets nothing.
    @Test func aPairingChangedDuringTheDrainReceivesNothing() async throws {
        let hub = ScriptedHub()
        let hubB = hubB
        let rig = try OutboxRig(hub: hub, fault: { step in
            if case .batchFormed = step { await hub.pair(pin: hubB) }
        })
        await hub.pair(pin: hubA)
        try await rig.commit(day1Points)
        await rig.outbox.flush()
        #expect(await hub.calls.isEmpty)
        #expect(await rig.outbox.previousHubWork() == PreviousHubWork(points: 3, deletes: 0))
    }

    @Test func pairingTheEarlierHubAgainLiftsTheHold() async throws {
        let rig = try await queueForHubA()
        await rig.hub.pair(pin: hubA)
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.outbox.previousHubWork() == nil)
        #expect(await rig.hub.calls == [.ingest(5), .ingest(3), .deleteDay(outboxDay2)])
    }
}
