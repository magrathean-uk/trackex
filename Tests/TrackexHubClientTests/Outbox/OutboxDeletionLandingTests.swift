import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// #91, #114, #132: a delete is confirmed only once every upload handed off before it, whose request may still land,
/// can no longer land; a reply before then sends the delete again. The hub here commits an abandoned upload late.
@Suite struct OutboxDeletionLandingTests {
    private let day1Points = outboxTrack(from: 0, count: 3)

    /// The upload of day 1 reaches the hub but the phone stops waiting; the day is deleted, the emptied batch retired
    /// and the delete sent. The abandoned upload then commits: the delete must not stand confirmed over it.
    @Test func anUploadThatLandsAfterTheDeleteIsDeletedAgainBeforeTheDeleteIsConfirmed() async throws {
        let deadlines = RetryRecorder()
        let rig = try OutboxRig(deadlines: deadlines)
        try await rig.commit(day1Points)
        await rig.hub.script(.landLater)
        await rig.outbox.flush()
        let deletions = rig.coordinator()
        let ticket = try await deletions.delete(.day(outboxDay1))

        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.calls == [.ingest(3), .deleteDay(outboxDay1)])
        #expect(try await deletions.state(of: ticket.id) == .pending(localDeleted: 3))
        #expect(deadlines.requested.last.map { $0 > PhoneStore.landingWindow - 30 } == true, "a flush for the resend")

        await rig.hub.landLate()
        await rig.outbox.flush()
        #expect(await rig.hub.calls.count == 2, "not sent again while the upload may still land")

        rig.clock.advance(PhoneStore.landingWindow)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(3), .deleteDay(outboxDay1), .deleteDay(outboxDay1)])
        #expect(try await deletions.state(of: ticket.id) == .confirmed(localDeleted: 3, hubDeleted: 3))
        #expect(await rig.hub.stored.isEmpty)
    }

    /// The same across a relaunch: the window is in the store, so a new outbox does not confirm the delete early.
    @Test func theRuleHoldsAcrossARelaunch() async throws {
        let database = try OutboxDatabase()
        let clock = OutboxClock()
        let hub = ScriptedHub()
        do {
            let rig = try OutboxRig(store: try PhoneStore(path: database.path, clock: clock.function), hub: hub, clock: clock)
            try await rig.commit(day1Points)
            await hub.script(.landLater)
            await rig.outbox.flush()
            _ = try await rig.coordinator().delete(.day(outboxDay1))
        }
        let rig = try OutboxRig(store: try PhoneStore(path: database.path, clock: clock.function), hub: hub, clock: clock)
        let deletions = rig.coordinator()
        let ticket = try #require(try await deletions.pending().first)
        await rig.outbox.flush(trigger: .relaunch)
        #expect(try await deletions.state(of: ticket.id) == .pending(localDeleted: 3))

        await hub.landLate()
        clock.advance(PhoneStore.landingWindow)
        let again = try OutboxRig(store: try PhoneStore(path: database.path, clock: clock.function), hub: hub, clock: clock)
        await again.outbox.flush(trigger: .relaunch)
        #expect(try await again.coordinator().state(of: ticket.id) == .confirmed(localDeleted: 3, hubDeleted: 3))
        #expect(await hub.stored.isEmpty)
    }

    /// A refusal is an answer: the request cannot land later, so the delete behind it is confirmed on its first reply.
    @Test func aRefusedUploadDoesNotHoldTheDelete() async throws {
        let rig = try OutboxRig()
        try await rig.commit(day1Points)
        await rig.hub.script(.fail(.server(status: 503, code: "busy")))
        await rig.outbox.flush()
        let deletions = rig.coordinator()
        let ticket = try await deletions.delete(.day(outboxDay1))
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.calls == [.ingest(3), .deleteDay(outboxDay1)])
        #expect(try await deletions.state(of: ticket.id) == .confirmed(localDeleted: 3, hubDeleted: 0))
    }
}
