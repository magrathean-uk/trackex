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

    @Test func aDeleteQueuedBehindARefusedBatchRunsAfterEveryPieceOfIt() async throws {
        let rig = try OutboxRig()
        let track = outboxTrack(from: 0, count: 4)
        try await rig.commit(track)
        await rig.hub.refuse([track[1]])
        await rig.hub.hold()
        let outbox = rig.outbox
        let flush = Task { await outbox.flush() }
        await rig.hub.waitUntilHeld()
        _ = try await rig.coordinator().delete(.day(outboxDay2))
        await rig.hub.release()
        await flush.value

        let calls = await rig.hub.calls
        #expect(calls.last == .deleteDay(outboxDay2), "the pieces keep the refused batch's place")
        #expect(calls.count { if case .ingest = $0 { true } else { false } } == 5)
        #expect(await rig.hub.stored.count == 3)
        #expect(try await rig.outbox.status().quarantinedPoints == 1)
    }

    @Test func heldPointsSentAgainAfterAnAreaDeleteCarryTheBreaksTheHubSetForThatArea() async throws {
        let rig = try OutboxRig()
        // Metres north along one track: the first circle holds the point at 30 m, the second lies on the
        // raw edge from 60 to 100 m with both ends outside it.
        let metres: [Double] = [0, 15, 30, 45, 60, 100]
        let track = metres.enumerated().map { index, offset in
            outboxTrack(from: Double(index) * 10, count: 1, startMetres: offset)[0]
        }
        try await rig.commit(track)
        await rig.hub.refuseEverything()
        await rig.outbox.flush()
        #expect(try await rig.outbox.status().quarantinedPoints == 6)

        let deletions = rig.coordinator()
        let longitude = track[0].longitude
        _ = try await deletions.delete(.area(ZoneCircle(
            centre: Coordinate(latitude: outboxNorth(30), longitude: longitude), radiusMetres: 10)))
        _ = try await deletions.delete(.area(ZoneCircle(
            centre: Coordinate(latitude: outboxNorth(80), longitude: longitude), radiusMetres: 12)))
        await rig.outbox.flush()
        #expect(try await deletions.pending().isEmpty, "both hub deletes ran before Send again")

        await rig.hub.stopRefusing()
        try await rig.outbox.sendQuarantinedAgain()
        let stored = await rig.hub.stored
        #expect(stored.count == 5)
        // As the hub's delete-area would have marked them: after the removed point, and across the circle.
        #expect(track.map { stored[HubKey($0)]?.breakBefore } == [false, false, nil, true, false, true])
    }

    @Test func aHeldPointWhoseEdgeToAPointOnTheHubCrossesALaterDeletedAreaIsHeldBack() async throws {
        let rig = try OutboxRig()
        // Metres (north, east): the held point is off to the east; only its edge to the point the hub
        // already holds passes through the circle, so no break the phone can send stops that line.
        let places: [(north: Double, east: Double)] = [(0, 0), (50, 40), (100, 0)]
        let track = places.enumerated().map { index, place in
            let base = outboxTrack(from: Double(index) * 10, count: 1, startMetres: place.north)[0]
            let metresPerDegree = Contract.earthRadiusMetres * cos(base.latitude * .pi / 180) * .pi / 180
            return Point(
                timestamp: base.timestamp, utcOffsetMinutes: 0, latitude: base.latitude,
                longitude: base.longitude + place.east / metresPerDegree, altitude: 100, horizontalAccuracy: 5,
                speed: 1.5, course: 0, source: .phone, event: nil)
        }
        try await rig.commit(track)
        await rig.hub.refuse([track[1]])
        await rig.outbox.flush()
        #expect(try await rig.outbox.status().quarantinedPoints == 1)
        #expect(await rig.hub.stored.count == 2)

        let deletions = rig.coordinator()
        let centre = Coordinate(
            latitude: (track[1].latitude + track[2].latitude) / 2, longitude: (track[1].longitude + track[2].longitude) / 2)
        let ticket = try await deletions.delete(.area(ZoneCircle(centre: centre, radiusMetres: 10)))
        #expect(ticket.localDeleted == 0)
        await rig.outbox.flush()
        #expect(try await deletions.pending().isEmpty, "the hub delete ran before Send again")

        await rig.hub.stopRefusing()
        #expect(try await rig.outbox.sendQuarantinedAgain() == 0)
        #expect(await rig.hub.stored[HubKey(track[1])] == nil, "the held point is not sent after the delete")
        let status = try await rig.outbox.status()
        #expect(status.quarantinedPoints == 1)
        #expect(status.quarantineReasons == [PhoneStore.deletedAreaCode])
    }

    @Test func sendAgainLeavesARefusedDeleteHeldWithItsReason() async throws {
        let rig = try OutboxRig()
        let track = outboxTrack(from: 0, count: 1)
        try await rig.commit(track)
        await rig.hub.refuse(track)
        await rig.outbox.flush()
        _ = try await rig.coordinator().delete(.day(outboxDay2))
        await rig.hub.script(.fail(.rejected(status: 400, code: "invalid_request", message: "no")))
        await rig.outbox.flush()
        #expect(try await rig.outbox.status().quarantinedOperations == 2)
        await rig.hub.stopRefusing()

        #expect(try await rig.outbox.sendQuarantinedAgain() == 1, "only the held back points are sent again")
        #expect(await rig.hub.calls == [.ingest(1), .deleteDay(outboxDay2), .ingest(1)],
                "the hub delete has no time cutoff, so it is never replayed")
        let status = try await rig.outbox.status()
        #expect(status.quarantinedOperations == 1)
        #expect(status.quarantinedPoints == 0)
        #expect(status.quarantineReasons == ["invalid_request"])
        #expect(try await rig.outbox.sendQuarantinedAgain() == 0)
    }

    @Test func sendAgainDuringABackoffKeepsTheDelay() async throws {
        let rig = try OutboxRig()
        let held = outboxTrack(from: 0, count: 1)
        try await rig.commit(held)
        await rig.hub.refuse(held)
        await rig.outbox.flush()
        try await rig.commit(outboxTrack(from: 100, count: 2))
        await rig.hub.script(.fail(.rejected(status: 429, code: "busy", message: "later")))
        await rig.outbox.flush()
        let retry = rig.clock.now.addingTimeInterval(5)
        #expect(await rig.outbox.nextRetry == retry)
        await rig.hub.stopRefusing()

        #expect(try await rig.outbox.sendQuarantinedAgain() == 1)
        #expect(await rig.outbox.nextRetry == retry, "Send again does not cut another operation's backoff")
        #expect(await rig.hub.ingestCalls == 2)

        rig.clock.advance(5)
        await rig.outbox.flush()
        #expect(try await rig.store.pendingPoints().isEmpty)
        #expect(await rig.hub.stored.count == 3)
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
