import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// Zones a context brings while a resend waits on the queue still apply to what that resend sends (round 3
/// blocker 4).
@MainActor @Suite struct WatchResendSelectionTests {
    private let zone = ZoneCircle(centre: watchPoint(50).coordinate, radiusMetres: 20)

    @Test func zonesThatChangeDuringTheSelectionAreAppliedBeforeSending() async throws {
        let queue = try WatchBatchQueue(persistence: MemoryPersistence())
        try await queue.append((40..<60).map { watchPoint($0) } + (90..<95).map { watchPoint($0) })
        try await queue.seal()
        // The first read gives the zones before the context, every later one those after it.
        var reads = 0
        let zone = zone
        let batches = try #require(try await WatchBatchQueue.batchesUnderCurrentZones(
            queue, zones: { reads += 1; return reads == 1 ? [] : [zone] }, outstanding: { [] }))
        let points = batches.flatMap(\.points)
        #expect(!points.isEmpty)
        #expect(points.allSatisfy { !ZoneSet(circles: [zone]).contains($0) })
        #expect(reads >= 3)
    }

    @Test func zonesThatKeepChangingSendNothing() async throws {
        let queue = try WatchBatchQueue(persistence: MemoryPersistence())
        try await queue.append((90..<95).map { watchPoint($0) })
        try await queue.seal()
        var reads = 0
        let zone = zone
        let batches = try await WatchBatchQueue.batchesUnderCurrentZones(
            queue, zones: { reads += 1; return reads.isMultiple(of: 2) ? [zone] : [] }, outstanding: { [] })
        #expect(batches == nil)
    }
}
