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
        #expect(await rig.hub.cutoffs == [deletedAt], "the first send carries the time the owner deleted")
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
        #expect(await rig.hub.cutoffs == [deletedAt, deletedAt])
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

    /// The copy is older than everything the phone uploaded: the deletion goes again, then the points still stored.
    @Test func aRestoredHubGetsTheDeletionAndThenThePointsThePhoneStillStores() async throws {
        let rig = try OutboxRig()
        let kept = outboxTrack(from: 0, count: 6)
        let doomed = outboxTrack(from: 86_400, count: 2, startMetres: 3000)
        await rig.hub.setStoreMark(HubStoreMark(instance: instance, deletions: 3))
        try await rig.commit(kept + doomed)
        await rig.outbox.flush()
        _ = try await rig.coordinator().delete(.day(outboxDay2))
        await rig.outbox.flush()
        #expect(await rig.hub.stored.count == 6)

        await rig.hub.setStored(doomed)
        await rig.hub.setStoreMark(HubStoreMark(instance: instance, deletions: 0))
        rig.clock.advance(60)
        // Any delete reply shows the lower mark.
        let other = LocalDay("2026-03-03")!
        _ = try await rig.coordinator().delete(.day(other))
        await rig.outbox.flush()
        #expect(await rig.hub.calls.suffix(3) == [.deleteDay(other), .deleteDay(outboxDay2), .ingest(6)])
        #expect(await rig.hub.stored.values.map(\.timestamp).sorted() == kept.map(\.timestamp))
        #expect(try await rig.store.pendingPoints().isEmpty)
    }

    /// Without a deletion since the backup the mark looks the same, so the owner asks.
    @Test func historySentAgainLeavesOutWhatAZoneCoversNowAndBreaksTheLineThere() async throws {
        let rig = try OutboxRig()
        let points = outboxTrack(from: 0, count: 6)
        try await rig.commit(points)
        await rig.outbox.flush()
        await rig.hub.setStored([])
        try await rig.store.zoneStore.save(Zone(id: UUID(), name: "Synthetic", circle: ZoneCircle(
            centre: points[2].coordinate, radiusMetres: 10)))

        #expect(try await rig.outbox.sendHistoryAgain() == 5)
        try await eventually("every other point again") { try await rig.store.pendingPoints().isEmpty }
        let sent = await rig.hub.stored.values.sorted { $0.timestamp < $1.timestamp }
        #expect(sent.map(\.timestamp) == [0, 1, 3, 4, 5].map { points[$0].timestamp })
        #expect(sent.map(\.breakBefore) == [false, false, true, false, false])
    }

    /// The hub broke the line at the deleted area on points the copy lacks, and it keeps no circle to do it again.
    @Test func historySentAgainNeverDrawsALineThroughADeletedArea() async throws {
        let rig = try OutboxRig()
        let points = outboxTrack(from: 0, count: 6)
        try await rig.commit(points)
        await rig.outbox.flush()
        _ = try await rig.coordinator().delete(.area(ZoneCircle(centre: points[2].coordinate, radiusMetres: 10)))
        await rig.outbox.flush()
        await rig.hub.setStored([])

        #expect(try await rig.outbox.sendHistoryAgain() == 5)
        try await eventually("the points that were not deleted") { try await rig.store.pendingPoints().isEmpty }
        let sent = await rig.hub.stored.values.sorted { $0.timestamp < $1.timestamp }
        #expect(sent.map(\.timestamp) == [0, 1, 3, 4, 5].map { points[$0].timestamp })
        #expect(sent.map(\.breakBefore) == [false, false, true, false, false])
        #expect(sent[1].keep && sent[2].keep, "the ends of the cut stay in the drawn line")
    }

    @Test func aHubWithManagedHistoryIsNotSentTheHistoryAgain() async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 2))
        await rig.outbox.flush()
        await rig.hub.setRecovery(.managed(HubRecoveryPosition(identity: "test-hub", generation: 1, revision: 5)))
        #expect(try await rig.outbox.sendHistoryAgain() == 0)
        #expect(try await rig.store.pendingPoints().isEmpty)
    }
}
