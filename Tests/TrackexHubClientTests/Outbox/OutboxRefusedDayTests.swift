import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// A day the hub refused to delete is gone from the phone and still on the hub, so the owner can ask again.
@Suite struct OutboxRefusedDayTests {
    @Test func aRefusedDayIsListedUntilANewDeleteIsAskedForAndConfirmed() async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 3) + outboxTrack(from: 86_400, count: 2, startMetres: 3000))
        await rig.outbox.flush()
        let deletions = rig.coordinator()
        await rig.hub.script(.fail(.rejected(status: 400, code: "invalid_date", message: "no")))
        let first = try await deletions.delete(.day(outboxDay1))
        await rig.outbox.flush()
        #expect(try await deletions.state(of: first.id) == .quarantined(localDeleted: 3, errorCode: "invalid_date"))
        #expect(try await deletions.refusedDays() == [first])
        // Sending again never replays it: that delete has no cutoff and the owner has not confirmed a new one.
        #expect(try await rig.outbox.sendQuarantinedAgain() == 0)
        #expect(await rig.hub.stored.count == 5)

        let second = try await deletions.delete(.day(outboxDay1))
        #expect(second.id != first.id)
        #expect(try await deletions.refusedDays().isEmpty, "asked for again and waiting for the hub")
        await rig.outbox.flush()
        #expect(try await deletions.state(of: second.id) == .confirmed(localDeleted: 0, hubDeleted: 3))
        #expect(try await deletions.refusedDays().isEmpty)
        #expect(try await rig.outbox.status().quarantinedOperations == 0)
        #expect(await rig.hub.stored.count == 2)
    }

    @Test func aDayRefusedTwiceIsListedOnceAndADeletedAreaNever() async throws {
        let rig = try OutboxRig()
        let deletions = rig.coordinator()
        let refusal = ScriptedHub.Reply.fail(.rejected(status: 400, code: "invalid_date", message: "no"))
        await rig.hub.script(refusal, refusal, refusal)
        _ = try await deletions.delete(.day(outboxDay1))
        _ = try await deletions.delete(.area(
            ZoneCircle(centre: Coordinate(latitude: outboxNorth(15), longitude: -30), radiusMetres: 20)))
        await rig.outbox.flush()
        let again = try await deletions.delete(.day(outboxDay1))
        await rig.outbox.flush()
        #expect(try await deletions.refusedDays() == [again])
    }
}
