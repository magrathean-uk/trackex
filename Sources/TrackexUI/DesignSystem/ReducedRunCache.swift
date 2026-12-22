import SwiftUI
import Synchronization

/// Reduced runs by series, run and column count, made when first drawn at a width and kept until the model goes.
final class ReducedRunCache: Sendable {
    private struct Key: Hashable {
        var series: String
        var run: Int
        var columns: Int
    }

    private let store = Mutex<[Key: (points: [CGPoint], tags: [Color]?)]>([:])
    private let builds = Mutex(0)

    /// How many reductions were made, for the tests.
    var buildCount: Int { builds.withLock { $0 } }

    func reduced(
        _ series: String, run: Int, columns: Int, make: () -> (points: [CGPoint], tags: [Color]?)
    ) -> (points: [CGPoint], tags: [Color]?) {
        let key = Key(series: series, run: run, columns: columns)
        if let hit = store.withLock({ $0[key] }) { return hit }
        let made = make()
        builds.withLock { $0 += 1 }
        store.withLock { cache in
            // A width the view no longer has is dropped: one resize keeps one entry per run.
            cache = cache.filter { $0.key.columns == columns }
            cache[key] = made
        }
        return made
    }
}
