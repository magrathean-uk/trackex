#if os(iOS) || os(macOS)
import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// #301: the warm lane's candidates, storage and sorting do not grow with how far the owner pans at one zoom.
@Suite struct TileSchedulerPanTests {
    private func view(column: Int32, zoom: Int32 = 14) -> [RouteTileKey] {
        (0..<4).flatMap { dx in (0..<5).compactMap { dy in RouteTileKey(z: zoom, x: 2_000 + column * 4 + dx, y: 3_000 + dy) } }
    }

    @Test func aLongPanKeepsTheCandidateSetBoundedAndPrefetchesNearTheView() async {
        let scheduler = RouteTileLoadScheduler(cached: { _ in nil }, sleep: { _ in })
        let loaded = Loaded()
        scheduler.cameraMoved(toZoom: 14)
        // 400 views of 20 tiles, 8,000 distinct keys travelled; a pan of ~8 km of tiles at this zoom.
        for column in 0..<400 {
            let keys = view(column: Int32(column))
            scheduler.request(keys, drawn: keys) { await loaded.add($0) }
        }
        await waitUntil { loaded.batches.contains { $0.contains { $0.z != 14 } } }
        let stats = scheduler.stats
        #expect(stats.candidateHighWater <= RouteTileLoadScheduler.maxDrawn)
        #expect(stats.candidateHighWater > 0)
        // The prefetch is of the newest views only: every key it asks for is near the last column drawn.
        let warm = loaded.batches.last { $0.allSatisfy { $0.z != 14 } } ?? []
        #expect(!warm.isEmpty && warm.count <= RouteTileLoadScheduler.maxPrefetch)
        // Deterministically: what the warm lane would ask for after the whole pan comes from the newest views only,
        // in z14 columns (a warm pass that ran mid-pan, under load, saw an earlier window of the same size).
        var recent = RouteTileLoadScheduler.RecentKeys(capacity: RouteTileLoadScheduler.maxDrawn)
        for column in 0..<400 { recent.formUnion(view(column: Int32(column))) }
        let asked = RouteTileLoadScheduler.prefetch(around: Set(recent.keys), cached: { _ in nil })
        let firstNewColumn = Int32(2_000 + 4 * 360)
        #expect(!asked.isEmpty && asked.allSatisfy { key in
            let column = key.z < 14 ? key.x << Int32(14 - key.z) : key.x >> Int32(key.z - 14)
            return key.z != 14 && column >= firstNewColumn
        })
        // The unbounded set this replaces: sorting every key passed, as the old warm pass did under the lock.
        let everything = Set((0..<400).flatMap { view(column: Int32($0)) })
        let clock = ContinuousClock()
        let sortTime = clock.measure { _ = everything.sorted() }
        print("pan bench (before: \(everything.count) candidates, sort \(sortTime))")
        print("pan bench: distinct keys 8000, candidate high-water \(stats.candidateHighWater),"
            + " longest lock \(stats.longestLockNanos) ns, prefetched \(stats.prefetched)")
        scheduler.stop()
    }

    @Test func recentKeysKeepTheNewestAndRefreshARepeat() {
        var recent = RouteTileLoadScheduler.RecentKeys(capacity: 3)
        let keys = (0..<5).map { RouteTileKey(z: 12, x: Int32($0), y: 0)! }
        recent.formUnion([keys[0], keys[1], keys[2]])
        recent.insert(keys[0])  // seen again: now the newest
        recent.insert(keys[3])  // evicts the oldest, keys[1]
        #expect(recent.keys == [keys[2], keys[0], keys[3]])
        recent.retain { $0.x != 2 }
        #expect(recent.count == 2)
    }

    @Test func aZoomChangeEmptiesTheCandidatesAndStopLeavesNoWarmWork() async throws {
        let scheduler = RouteTileLoadScheduler(cached: { _ in nil }, sleep: { _ in })
        defer { scheduler.stop() }
        let loaded = Loaded()
        scheduler.cameraMoved(toZoom: 14)
        let keys = view(column: 0)
        scheduler.request(keys, drawn: keys) { await loaded.add($0) }
        try await requireEvent("the old zoom's batch and prefetch loaded") { loaded.batches.count >= 2 }
        // The prefetch after the first batch of the new zoom is around that batch only.
        scheduler.cameraMoved(toZoom: 10)
        let moved = (0..<4).compactMap { RouteTileKey(z: 10, x: 500 + $0, y: 300) }
        scheduler.request(moved, drawn: moved) { await loaded.add($0) }
        try await requireEvent("the new zoom's batch and prefetch loaded") { loaded.batches.count >= 4 }
        #expect(loaded.batches[2] == moved)
        let warm = loaded.batches[3]
        #expect(!warm.isEmpty && warm.allSatisfy { $0.z == 9 || $0.z == 11 }, "no candidate is left from the old zoom")
        scheduler.stop()
        let before = loaded.batches.count
        scheduler.request(keys, drawn: keys) { await loaded.add($0) }
        try? await Task.sleep(for: .milliseconds(40))
        #expect(loaded.batches.count == before, "nothing is queued after stop")
    }
}

private final class Loaded: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [[RouteTileKey]] = []
    var batches: [[RouteTileKey]] { lock.withLock { all } }
    func add(_ keys: [RouteTileKey]) async { lock.withLock { all.append(keys) } }
}
#endif
