import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// The watch queue keeps and sends no fix a zone covers, also one queued before the zone arrived (round 2 blocker 2).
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
        let third = try #require(await queue.batchesToSend(outstanding: []).last)
        #expect(third.points.first?.breakBefore == true)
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
}
