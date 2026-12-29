import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// An older main value comes back with a held fix that was released and sealed since. The break owed for the rollback
/// belongs after that fix. Synthetic points and zones only.
@MainActor
@Suite struct WatchQueueRestoredBreakTests {
    private let zoneFilter = ZoneFilter()

    /// Far enough from the track that it and its edges stay clear; a coarse enough fix still reaches it.
    private let farZone = ZoneCircle(centre: watchPoint(0, lat: 50.01).coordinate, radiusMetres: 50)

    /// Batches 1 to 3, the older main value holding fix 10, then batch 4 releasing it.
    private func restored(
        debt: Bool = false, witnessed: Bool = true
    ) async throws -> (persistence: MemoryPersistence, stale: ZoneFilterState) {
        let persistence = MemoryPersistence(witnessed: witnessed)
        let queue = try WatchBatchQueue(persistence: persistence)
        for second in 0..<3 {
            try await queue.append([watchPoint(second)])
            try await queue.seal()
        }
        if debt {
            try await queue.reconcile(zones: [farZone])
            try await queue.append([watchPoint(5, lat: 50.01)])
        }
        var state = ZoneFilterState()
        let released = zoneFilter.filter([watchPoint(10)], zones: [farZone], state: &state)
        try await queue.append(released, filterState: state)
        let older = try #require(try persistence.load())
        let stale = state
        var coarse = watchPoint(20)
        coarse.horizontalAccuracy = 3000
        let after = zoneFilter.filter([coarse], zones: [farZone], state: &state)
        #expect(after.map(\.timestamp) == [watchPoint(10).timestamp] && state.previousRaw == nil)
        try await queue.append(after, filterState: state)
        #expect(try await queue.seal().map(\.seq) == [4])
        persistence.setMain(older)
        return (persistence, stale)
    }

    /// Records fix 30 as the app does after a launch, ends the stretch and seals.
    private func recordN(
        _ queue: WatchBatchQueue, stored: ZoneFilterState, zones: [ZoneCircle]
    ) async throws -> [WatchBatch] {
        let recorder = PointRecorder(filter: zoneFilter)
        let launch = queue.openedFilterState(orStored: stored).withoutInterior(zones: zones)
        recorder.add(.points([watchPoint(30)]))
        recorder.add(.finish)
        _ = try await recorder.write(to: queue, orStored: launch, zones: { zones })
        try await queue.reconcile(zones: zones)
        return try await queue.seal()
    }

    private func times(_ points: [Point]) -> [Date] { points.map(\.timestamp) }

    @Test(arguments: [false, true], [false, true])
    func theRestoredHeldFixKeepsItsOwnBreakAndTheNextOneIsBroken(debt: Bool, witnessed: Bool) async throws {
        let (persistence, stale) = try await restored(debt: debt, witnessed: witnessed)
        let queue = try WatchBatchQueue(persistence: persistence)
        let batches = try await recordN(queue, stored: stale, zones: [farZone])
        #expect(batches.map(\.seq) == [5])
        let points = batches.flatMap(\.points)
        #expect(times(points) == times([watchPoint(10), watchPoint(30)]))
        #expect(points.map(\.breakBefore) == [debt, true])
    }

    /// The one main save fails or goes through; restarts after it move nothing twice. The tracker's copy is empty,
    /// equal to the restored one or older than it.
    @Test(arguments: 0...1)
    func aFailedSaveAndRestartsKeepTheHeldFixOnce(writes: Int) async throws {
        let (persistence, stale) = try await restored()
        persistence.failWrites(after: writes)
        let first = try? WatchBatchQueue(persistence: persistence)
        #expect((first == nil) == (writes == 0))
        persistence.failWrites(after: nil)
        _ = try WatchBatchQueue(persistence: persistence)
        let queue = try WatchBatchQueue(persistence: persistence)
        #expect(await queue.pendingPointCount == 1)
        var older = ZoneFilterState()
        _ = zoneFilter.filter([watchPoint(8)], zones: [farZone], state: &older)
        for stored in [ZoneFilterState(), stale, older] {
            let chosen = queue.openedFilterState(orStored: stored)
            #expect(chosen.held == nil && chosen.previousRaw == nil && chosen.previousRawInside)
        }
        let points = try await recordN(queue, stored: stale, zones: [farZone]).flatMap(\.points)
        #expect(times(points) == times([watchPoint(10), watchPoint(30)]))
        #expect(points.map(\.breakBefore) == [false, true])
    }

    /// The tracker's copy is later than the restored value: its held fix is not in the queue yet, and what was lost
    /// lies before it.
    @Test func aLaterTrackerFixTakesTheBreak() async throws {
        let (persistence, _) = try await restored()
        var later = ZoneFilterState()
        _ = zoneFilter.filter([watchPoint(25)], zones: [farZone], state: &later)
        let queue = try WatchBatchQueue(persistence: persistence)
        let points = try await recordN(queue, stored: later, zones: [farZone]).flatMap(\.points)
        #expect(times(points) == times([watchPoint(10), watchPoint(25), watchPoint(30)]))
        #expect(points.map(\.breakBefore) == [false, true, false])
    }

    @Test func aZoneAddedSinceStillDropsTheHeldFix() async throws {
        let (persistence, stale) = try await restored()
        let zone = ZoneCircle(centre: watchPoint(10).coordinate, radiusMetres: 10)
        let queue = try WatchBatchQueue(persistence: persistence)
        try await queue.reconcile(zones: [zone])
        let points = try await recordN(queue, stored: stale, zones: [zone]).flatMap(\.points)
        #expect(times(points) == times([watchPoint(30)]))
        #expect(points.map(\.breakBefore) == [true])
    }
}
