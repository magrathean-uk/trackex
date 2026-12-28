import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// The watch queue keeps and sends no fix a zone covers, also one queued before the zone arrived (round 2 blocker 2).
/// The exception is a sealed batch the zone covers wholly: it is still sent, and the phone stores none of it.
@Suite struct WatchQueueZoneTests {
    /// About 20 m around the fix of second 50: seconds 32 to 68 lie inside.
    private let zone = ZoneCircle(centre: watchPoint(50).coordinate, radiusMetres: 20)
    private var set: ZoneSet { ZoneSet(circles: [zone]) }

    private func queued(_ queue: WatchBatchQueue) async throws -> [Point] {
        let sent = await queue.batchesToSend(outstanding: []).flatMap(\.points)
        return sent + (try await queue.seal().flatMap(\.points))
    }

    @Test func aZoneArrivingAfterThePointsRemovesThemFromPendingAndSealedBatches() async throws {
        let queue = try WatchBatchQueue(persistence: MemoryPersistence())
        try await queue.append((0..<40).map { watchPoint($0) })
        try await queue.seal()
        try await queue.append((40..<100).map { watchPoint($0) })

        try await queue.reconcile(zones: [zone])
        let points = try await queued(queue)
        #expect(!points.isEmpty)
        #expect(points.allSatisfy { !set.contains($0) })
        #expect(points.first { $0.timestamp > watchPoint(50).timestamp }?.breakBefore == true)
        #expect(await queue.lastSeq == 2)
    }

    @Test func pointsFilteredWithTheOldZonesAreDroppedOnAppend() async throws {
        let queue = try WatchBatchQueue(persistence: MemoryPersistence())
        try await queue.reconcile(zones: [zone])
        try await queue.append((25..<80).map { watchPoint($0) }, filterState: ZoneFilterState())
        let points = try await queued(queue)
        #expect(points.allSatisfy { !set.contains($0) })
        #expect(points.first { $0.timestamp > watchPoint(50).timestamp }?.breakBefore == true)
    }

    @Test func aSealedBatchTheZoneCoversWhollyStillBreaksTheNextOne() async throws {
        let queue = try WatchBatchQueue(persistence: MemoryPersistence())
        try await queue.append((0..<20).map { watchPoint($0) })
        try await queue.seal()
        try await queue.append((40..<60).map { watchPoint($0) })
        try await queue.seal()
        try await queue.append((90..<95).map { watchPoint($0) })
        try await queue.seal()

        try await queue.reconcile(zones: [zone])
        let sent = await queue.batchesToSend(outstanding: [])
        #expect(sent.map(\.seq) == [1, 2, 3])
        #expect(sent[1].points.count == 20 && sent[1].points.allSatisfy { set.contains($0) }, "a batch cannot be empty")
        #expect(sent[2].points.first?.breakBefore == true)
    }

    /// The phone's side of that exception: its own zone check drops every point, and the batch is still acknowledged.
    @Test func thePhoneStoresNothingOfABatchTheZoneCoversWholly() async throws {
        let h = try await ReceiverHarness(zones: [zone])
        try await h.launchPhone()
        let batch = try await h.seal((40..<60).map { watchPoint($0) })
        #expect(batch.points.allSatisfy { set.contains($0) })
        #expect(try await h.transfer(batch).ackedSeq == 1)
        #expect(try await h.pending().isEmpty)
    }

    @Test func aRemovedLastPointLeavesTheBreakToTheNextAppend() async throws {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        try await queue.append((20..<45).map { watchPoint($0) })
        try await queue.reconcile(zones: [zone])

        let reopened = try WatchBatchQueue(persistence: persistence)
        try await reopened.reconcile(zones: [zone])
        try await reopened.append([watchPoint(90)])
        let points = try await queued(reopened)
        #expect(points.last?.breakBefore == true)
        #expect(points.allSatisfy { !set.contains($0) })
    }

    /// Without zones nothing is stripped or written, and a break owed since the last zone still reaches the next point,
    /// also after a restart.
    @Test func removingTheLastZoneKeepsThePointsAndTheOwedBreak() async throws {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        try await queue.append((0..<20).map { watchPoint($0) })
        try await queue.seal()
        try await queue.append((20..<45).map { watchPoint($0) })
        try await queue.reconcile(zones: [zone])
        let sealed = await queue.batchesToSend(outstanding: [])
        let waiting = await queue.pendingPointCount
        let writes = (persistence.mainWrites, persistence.batchWrites)

        try await queue.reconcile(zones: [])
        #expect((persistence.mainWrites, persistence.batchWrites) == writes)
        #expect(await queue.batchesToSend(outstanding: []) == sealed)
        #expect(await queue.pendingPointCount == waiting)

        let reopened = try WatchBatchQueue(persistence: persistence)
        try await reopened.reconcile(zones: [])
        // Second 50 was inside the zone that is gone, so its point is kept now.
        try await reopened.append([watchPoint(50), watchPoint(51)])
        let points = try await queued(reopened)
        #expect(points.count == sealed.flatMap(\.points).count + waiting + 2)
        #expect(points.filter(\.breakBefore).map(\.timestamp) == [watchPoint(50).timestamp])
    }

    /// The checkpoint loses the anchor of a zone that is gone also when no zone is left.
    @Test func removingTheLastZoneClearsItsAnchorFromTheCheckpoint() async throws {
        let queue = try WatchBatchQueue(persistence: MemoryPersistence())
        let inside = ZoneFilterState(previousRaw: watchPoint(50), previousRawInside: true)
        try await queue.append([watchPoint(1)], filterState: inside)
        try await queue.reconcile(zones: [])
        let cleaned = await queue.filterState(orStored: ZoneFilterState())
        #expect(cleaned == ZoneFilterState(previousRaw: nil, previousRawInside: true))
        #expect(await queue.pendingPointCount == 1)
    }
}
