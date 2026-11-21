import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// A permanent refusal of a batch is split until the bad points are alone; only those stay held back.
@Suite struct OutboxQuarantineTests {
    /// Requests for one original batch: at most `maxSplits` refusals plus one send per resulting operation.
    private let bound = 2 * PhoneStore.maxSplitsPerBatch + 1

    @Test(arguments: [500, 502, 503])
    func aServerFailureBacksOffAndIsSentAgain(status: Int) async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 4))
        await rig.hub.script(.fail(.server(status: status, code: nil)))
        await rig.outbox.flush()
        #expect(try await rig.outbox.status().quarantinedOperations == 0)
        rig.clock.advance(5)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(4), .ingest(4)])
        #expect(try await rig.store.pendingPoints().isEmpty)
    }

    @Test func aBusyReplyInsideASplitIsRetriedAndTheSplitCarriesOn() async throws {
        let rig = try OutboxRig()
        let track = outboxTrack(from: 0, count: 8)
        try await rig.commit(track)
        await rig.hub.script(
            .fail(.rejected(status: 400, code: "invalid_body", message: "no")),
            .fail(.rejected(status: 429, code: "busy", message: "later")))
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(8), .ingest(4)])
        #expect(await rig.outbox.nextRetry == rig.clock.now.addingTimeInterval(5))
        rig.clock.advance(5)
        await rig.outbox.flush()
        #expect(try await rig.store.pendingPoints().isEmpty)
        #expect(await rig.hub.stored.count == 8)
        #expect(try await rig.outbox.status().quarantinedOperations == 0)
    }

    @Test func aRefusedBatchIsSplitDownToTheBadPointAndTheRestIsDelivered() async throws {
        let rig = try OutboxRig()
        let track = outboxTrack(from: 0, count: 20)
        try await rig.commit(track)
        await rig.hub.refuse([track[13]])
        await rig.outbox.flush()

        #expect(await rig.hub.stored.count == 19)
        #expect(await rig.hub.stored[HubKey(track[13])] == nil)
        let status = try await rig.outbox.status()
        #expect(status.quarantinedOperations == 1)
        #expect(status.quarantinedPoints == 1)
        #expect(status.pendingPoints == 1)
        #expect(status.queuedOperations == 0)
        #expect(status.quarantineReasons == ["invalid_body"])
        #expect(try await rig.store.pendingPoints() == [track[13]], "the bad point is kept, never deleted")
        #expect(await rig.hub.ingestCalls <= 2 * 5 + 1, "halving 20 points takes at most five splits")
        #expect(await rig.outbox.nextRetry == nil)
        let before = await rig.hub.ingestCalls
        rig.clock.advance(600)
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.ingestCalls == before, "an isolated point is not sent again by itself")
    }

    @Test func severalBadPointsAreIsolatedWithinTheBound() async throws {
        let rig = try OutboxRig()
        let track = outboxTrack(from: 0, count: 100)
        try await rig.commit(track)
        await rig.hub.refuse([track[3], track[50], track[99]])
        await rig.outbox.flush()
        #expect(await rig.hub.stored.count == 97)
        let status = try await rig.outbox.status()
        #expect(status.quarantinedPoints == 3)
        #expect(status.pendingPoints == 3)
        #expect(await rig.hub.ingestCalls <= bound)
    }

    @Test func aHubThatRefusesEverythingCostsAtMostTheBoundAndHoldsTheRest() async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 1000))
        await rig.hub.refuseEverything()
        await rig.outbox.flush()
        #expect(await rig.hub.ingestCalls == bound, "32 splits, then every piece is sent once and held")
        let status = try await rig.outbox.status()
        #expect(status.quarantinedPoints == 1000)
        #expect(status.queuedOperations == 0)
        rig.clock.advance(600)
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.ingestCalls == bound, "no further requests without Send again")
    }

    @Test func sendAgainMovesHeldPointsBackOnceAndASecondRefusalHoldsThemAgain() async throws {
        let rig = try OutboxRig()
        let track = outboxTrack(from: 0, count: 6)
        try await rig.commit(track)
        await rig.hub.refuse([track[2]])
        await rig.outbox.flush()
        #expect(try await rig.outbox.status().quarantinedPoints == 1)
        let before = await rig.hub.ingestCalls

        let moved = try await rig.outbox.sendQuarantinedAgain()
        #expect(moved == 1)
        #expect(await rig.hub.ingestCalls == before + 1, "sent once")
        let status = try await rig.outbox.status()
        #expect(status.quarantinedPoints == 1, "refused again: held again")
        #expect(status.quarantineReasons == ["invalid_body"])
        rig.clock.advance(600)
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.ingestCalls == before + 1, "not sent a third time without another Send again")
    }

    @Test func sendAgainDeliversPointsOnceTheHubAcceptsThem() async throws {
        let rig = try OutboxRig()
        let track = outboxTrack(from: 0, count: 6)
        try await rig.commit(track)
        await rig.hub.refuse([track[2]])
        await rig.outbox.flush()
        await rig.hub.stopRefusing()

        #expect(try await rig.outbox.sendQuarantinedAgain() == 1)
        #expect(await rig.hub.stored.count == 6)
        #expect(try await rig.outbox.status() == OutboxStatus(lastUploadAt: rig.clock.now))
        #expect(try await rig.outbox.sendQuarantinedAgain() == 0)
    }

    @Test func aRestartKeepsTheHeldPointsTheirReasonAndSendAgain() async throws {
        let database = try OutboxDatabase()
        let hub = ScriptedHub()
        let track = outboxTrack(from: 0, count: 6)
        do {
            let rig = try OutboxRig(store: database.open(), hub: hub)
            try await rig.commit(track)
            await hub.refuse([track[4]])
            await rig.outbox.flush()
        }
        let relaunched = try OutboxRig(store: database.open(), hub: hub)
        let status = try await relaunched.outbox.status()
        #expect(status.quarantinedPoints == 1)
        #expect(status.quarantineReasons == ["invalid_body"])
        let before = await hub.ingestCalls
        await relaunched.outbox.flush(trigger: .relaunch)
        #expect(await hub.ingestCalls == before, "held points are not sent by a relaunch")

        await hub.stopRefusing()
        #expect(try await relaunched.outbox.sendQuarantinedAgain() == 1)
        #expect(try await relaunched.store.pendingPoints().isEmpty)
    }
}
