import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// Uploads wait while the zones are not settled (DEC-061); deletions still go.
@Suite struct OutboxZoneGateTests {
    @Test func noBatchIsFormedOrSentUntilTheZonesAreSettled() async throws {
        let settled = Mutex(false)
        let rig = try OutboxRig(uploadsAllowed: { settled.withLock { $0 } })
        try await rig.commit(outboxTrack(from: 0, count: 3))
        await rig.outbox.flush()
        #expect(await rig.hub.calls.isEmpty)
        #expect(try await rig.store.operations().isEmpty)
        #expect(try await rig.store.pendingPoints().count == 3)
        // A deletion is not a point upload: it is sent.
        _ = try await rig.coordinator().delete(.day(outboxDay2))
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.deleteDay(outboxDay2)])
        settled.withLock { $0 = true }
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.deleteDay(outboxDay2), .ingest(3)])
        #expect(try await rig.store.pendingPoints().isEmpty)
    }
}
