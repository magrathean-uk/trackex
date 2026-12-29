import SwiftUI
import Synchronization

/// The reduced runs of one drawn width, by series and run: each made when first drawn at that width, and all dropped
/// together when a run is drawn at another width. One resize so keeps one entry per run.
final class ReducedRunCache: Sendable {
    typealias Reduced = (points: [CGPoint], tags: [Color]?)

    private struct Key: Hashable {
        var series: String
        var run: Int
    }

    private struct Held {
        var columns: Int
        var runs: [Key: Reduced] = [:]
    }

    private let held = Mutex(Held(columns: 0))
    private let builds = Mutex(0)

    /// How many reductions were made, for the tests.
    var buildCount: Int { builds.withLock { $0 } }

    func reduced(_ series: String, run: Int, columns: Int, make: () -> Reduced) -> Reduced {
        let key = Key(series: series, run: run)
        if let hit = held.withLock({ $0.columns == columns ? $0.runs[key] : nil }) { return hit }
        let made = make()
        builds.withLock { $0 += 1 }
        held.withLock { held in
            if held.columns != columns { held = Held(columns: columns) }
            held.runs[key] = made
        }
        return made
    }
}

extension TrackexSeriesCanvas.Model {
    /// What to draw of one run at a width: its points and, when the series colours its segments, their colours.
    /// A stepped series needs every sample, and a sparse run is drawn whole: neither goes through the cache.
    func drawnRun(_ index: Int, of series: TrackexSeriesCanvas.Series, columns: Int) -> ReducedRunCache.Reduced {
        let run = series.runs[index]
        var colours: [Color]?
        if let all = series.segmentColours, all.indices.contains(index), all[index].count == run.count - 1 {
            colours = all[index]
        }
        guard !series.isStepped, RunReduction.isDense(count: run.count, columns: columns) else { return (run, colours) }
        return reductions.reduced(series.id, run: index, columns: columns) {
            RunReduction.reduce(run, tags: colours, domain: xDomain, columns: columns)
        }
    }
}
