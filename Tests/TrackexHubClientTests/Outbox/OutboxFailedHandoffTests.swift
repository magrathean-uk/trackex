import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// A send that failed hands nothing off: a zone saved before the retry keeps its covered fix from the hub (round 3
/// blocker 2, pre-review).
@Suite("Outbox: a failed send and a zone saved before the retry")
struct OutboxFailedHandoffTests {
    @Test func theRetryOfAFailedSendLeavesOutAFixAZoneNowCovers() async throws {
        let rig = try OutboxRig()
        let points = outboxTrack(from: 0, count: 2, startMetres: 0) + outboxTrack(from: 600, count: 1, startMetres: 2000)
        try await rig.commit(points)
        await rig.hub.script(.fail(.unreachable))
        await rig.outbox.flush()
        #expect(await rig.hub.stored.isEmpty)

        let zone = ZoneCircle(centre: Coordinate(latitude: outboxNorth(0), longitude: -30), radiusMetres: 100)
        try await rig.store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        await rig.outbox.flush(trigger: .relaunch)
        let sent = await rig.hub.stored.values
        #expect(sent.count == 1)
        #expect(sent.allSatisfy { !ZoneSet(circles: [zone]).contains($0) })
    }
}
