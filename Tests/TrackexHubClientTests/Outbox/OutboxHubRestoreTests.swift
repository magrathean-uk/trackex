import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// Issue #216 (DEC-064): after a restore the confirmed deletions go again, with the tombstone's time as the
/// hub's `before_ms`, so points recorded since the first deletion stay on the hub.
@Suite struct OutboxHubRestoreTests {
    private let instance = "aaaa"

    @Test func aResentDeletionKeepsThePointsRecordedAfterTheFirstOne() async throws {
        let rig = try OutboxRig()
        // The clock is noon on 4 March (UTC offset 0): today's points are before and after the deletion.
        let today = LocalDay("2026-03-04")!
        let beforeDeletion = outboxTrack(from: 3 * 86_400 - 3600, count: 3)
        let afterDeletion = outboxTrack(from: 3 * 86_400 + 3600, count: 3, startMetres: 600)
        await rig.hub.setStoreMark(HubStoreMark(instance: instance, deletions: 0))
        try await rig.commit(beforeDeletion)
        await rig.outbox.flush()
        #expect(await rig.hub.stored.count == 3)
        #expect(try await rig.store.observeHubStore(HubStoreMark(instance: instance, deletions: 0), requestedAt: rig.clock.now) == false)

        // The owner deletes today and the hub confirms (it now counts one deletion).
        let deletedAt = rig.clock.now
        _ = try await rig.coordinator().delete(.day(today))
        rig.clock.advance(60)
        await rig.outbox.flush()
        #expect(await rig.hub.stored.isEmpty)
        #expect(await rig.hub.cutoffs == [nil], "the first send is the plain request")
        #expect(try await rig.store.pendingDeletes().isEmpty)

        // The hub is restored from the copy made before the deletion; recording goes on and uploads to it.
        await rig.hub.setStored(beforeDeletion)
        await rig.hub.setStoreMark(HubStoreMark(instance: instance, deletions: 0))
        rig.clock.advance(7200)
        try await rig.commit(afterDeletion)
        await rig.outbox.flush()
        #expect(await rig.hub.stored.count == 6)

        // A history read sees the lower count: the deletion is queued again and one flush repairs the hub.
        #expect(try await rig.store.observeHubStore(HubStoreMark(instance: instance, deletions: 0), requestedAt: rig.clock.now))
        #expect(try await rig.store.pendingDeletes().count == 1)
        await rig.outbox.flush()
        let kept = await rig.hub.stored.values.map(\.timestamp).sorted()
        #expect(kept == afterDeletion.map(\.timestamp), "only what was recorded after the deletion stays")
        #expect(await rig.hub.cutoffs == [nil, deletedAt])
        #expect(try await rig.store.pendingDeletes().isEmpty)
    }

    @Test func aDeleteFromAHubWithoutAMarkIsNeverSentWithACutoff() async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 3 * 86_400 - 3600, count: 2))
        let ticket = try await rig.coordinator().delete(.day(LocalDay("2026-03-04")!))
        await rig.outbox.flush()
        #expect(await rig.hub.cutoffs == [nil])
        #expect(try await rig.store.resendCutoff(of: ticket.id.rawValue) == nil)
    }

    /// The restored copy still holds an import undone since: its keys are deleted again.
    @Test func aConfirmedImportUndoIsSentAgainAfterARestore() async throws {
        let rig = try OutboxRig()
        let points = outboxTrack(from: 0, count: 3).map { point in
            var point = point
            point.source = .gpx
            return point
        }
        _ = try await rig.store.pointSink.importing(.gpx, title: "a.gpx")
            .commit(points, origin: .gpx(routeID: "a#0"), endOfStream: true)
        await rig.outbox.flush()
        let copy = Array(await rig.hub.stored.values)
        #expect(copy.count == 3)
        try await rig.store.undoImport(try #require(try await rig.store.importRuns().first).id)
        await rig.outbox.flush()
        #expect(await rig.hub.stored.isEmpty)
        try await rig.store.observeHubStore(HubStoreMark(instance: instance, deletions: 3), requestedAt: rig.clock.now)

        await rig.hub.setStored(copy)
        rig.clock.advance(60)
        #expect(try await rig.store.observeHubStore(HubStoreMark(instance: instance, deletions: 0), requestedAt: rig.clock.now))
        await rig.outbox.flush()
        #expect(await rig.hub.stored.isEmpty)
        #expect(try await rig.store.importRuns().first?.hubUndo == .done)
    }
}
