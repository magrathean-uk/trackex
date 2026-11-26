import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

@Suite("Outbox: the unreachable-hub notice")
struct OutboxHubReachTests {
    @Test func theNoticeShowsAfterTenMinutesOfUnreachableSendsAndClearsOnTheNextSuccess() async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 2))
        await rig.hub.script(.fail(.unreachable), .fail(.unreachable), .fail(.unreachable))

        await rig.outbox.flush()
        let since = try #require(await rig.outbox.hubUnreachableSince())
        #expect(since == rig.clock.now)
        func shows() async throws -> Bool {
            let pending = try await rig.outbox.status().pendingPoints
            return HubReachNotice.shows(
                unreachableSince: await rig.outbox.hubUnreachableSince(), pendingPoints: pending, now: rig.clock.now)
        }
        #expect(try await !shows())

        rig.clock.advance(HubReachNotice.delay - 1)
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.outbox.hubUnreachableSince() == since, "a later failure keeps the start")
        #expect(try await !shows(), "one second short of the delay")

        rig.clock.advance(1)
        await rig.outbox.flush(trigger: .relaunch)
        #expect(try await shows())
        #expect(HubReachNotice.showsAt(unreachableSince: since) == since.addingTimeInterval(HubReachNotice.delay))

        await rig.outbox.flush(trigger: .relaunch)
        #expect(try await rig.store.pendingPoints().isEmpty)
        #expect(await rig.outbox.hubUnreachableSince() == nil)
        #expect(try await !shows())
    }

    @Test func aHubThatAnswersWithAnErrorEndsTheUnreachablePeriod() async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 1))
        await rig.hub.script(.fail(.unreachable), .fail(.server(status: 503, code: nil)), .fail(.unreachable))
        await rig.outbox.flush()
        #expect(await rig.outbox.hubUnreachableSince() != nil)
        rig.clock.advance(HubReachNotice.delay)
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.outbox.hubUnreachableSince() == nil, "a 503 means the hub was reached")
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.outbox.hubUnreachableSince() == rig.clock.now, "a new period starts")
    }

    @Test func nothingWaitingShowsNoNotice() {
        let since = Date(timeIntervalSince1970: outboxNoon)
        #expect(!HubReachNotice.shows(
            unreachableSince: since, pendingPoints: 0, now: since.addingTimeInterval(HubReachNotice.delay * 3)))
        #expect(!HubReachNotice.shows(unreachableSince: nil, pendingPoints: 5, now: since))
    }
}
