import Foundation
import TrackexCore
import TrackexStore

// MARK: Partial tracks

extension HistoryStore {
    /// A partial reply leaves cold days out (#96): the saved complete reply fills them in, scrubbed as now. Each
    /// filled day keeps the saved reply's read time (`HistoryValue.dayFetchedAt`), so a deleted area still cuts what
    /// it adds while the fresh days keep their own, later read time.
    func filledFromSaved(_ days: [DayTrack], key: CacheKey) async throws -> ([DayTrack], [LocalDay: Date]) {
        guard let saved = cache.load(key, as: DayTrackRecord.self) else { return (days, [:]) }
        let scrub = try await self.scrub(for: key, readSince: saved.readSince)
        let fresh = Set(days.map(\.date))
        let filled = saved.pages.map { scrub.tracks($0) }.flatMap(\.items).map(\.value).filter { !fresh.contains($0.date) }
        let readAt = Dictionary(filled.map { ($0.date, saved.fetchedAt) }, uniquingKeysWith: { first, _ in first })
        return ((days + filled).sorted { $0.date < $1.date }, readAt)
    }
}

// MARK: Day detail merge

extension HistoryStore {
    /// Day detail from hub, cached and pending points with breaks across undone keys (DEC-060). A hub
    /// break can be an explicit segment start as well as a tombstone-derived break. Without provenance,
    /// preserve it and also mark the first merged point after an undone key.
    static func dayPoints(hub: [Point], pending: [Point], undone: [HistoryUndoneKey]) -> [Point] {
        breakAcrossUndone(merge(hub, pending: pending), gaps: UndoneGaps(undone))
    }

    /// Sets `break_before` on a point when a key an import undo removed (DEC-060) lies strictly between it
    /// and the previous point of its source, so no line is drawn or counted across the undone span. Derived
    /// after cached, fresh and pending points are merged, so the rule holds whichever of them arrived first.
    static func breakAcrossUndone(_ points: [Point], undone: [HistoryUndoneKey]) -> [Point] {
        breakAcrossUndone(points, gaps: UndoneGaps(undone))
    }

    private static func breakAcrossUndone(_ points: [Point], gaps: UndoneGaps) -> [Point] {
        guard !gaps.isEmpty else { return points }
        var previous: [PointSource: Int64] = [:]
        return points.map { point in
            var point = point
            let now = point.milliseconds
            if !point.breakBefore, let before = previous[point.source], gaps.between(point.source, before, now) {
                point.breakBefore = true
            }
            previous[point.source] = now
            return point
        }
    }

    /// Undone keys per source, ascending.
    struct UndoneGaps {
        private var keys: [PointSource: [Int64]] = [:]

        init(_ undone: [HistoryUndoneKey]) {
            for key in undone { keys[key.source, default: []].append(key.milliseconds) }
            for source in keys.keys { keys[source]!.sort() }
        }

        var isEmpty: Bool { keys.isEmpty }

        /// Whether an undone key of `source` lies strictly between `after` and `before`.
        func between(_ source: PointSource, _ after: Int64, _ before: Int64) -> Bool {
            guard let times = keys[source] else { return false }
            // First key after `after` (binary search); true when it is also before `before`.
            var low = 0
            var high = times.count
            while low < high {
                let mid = (low + high) / 2
                if times[mid] <= after { low = mid + 1 } else { high = mid }
            }
            return low < times.count && times[low] < before
        }
    }

    /// Hub points in reply order, plus pending points, ordered by timestamp and source priority. Old hub
    /// detail has no Watch install identity, so its Watch points cannot suppress ambiguous pending rows.
    static func merge(_ hubPoints: [Point], pending: [Point]) -> [Point] {
        struct Key: Hashable { let ms: Int64; let source: PointSource }
        func key(_ p: Point) -> Key { Key(ms: Int64((p.timestamp.timeIntervalSince1970 * 1000).rounded()), source: p.source) }
        let known = Set(hubPoints.map(key))
        let extra = pending.filter { $0.source == .watch || !known.contains(key($0)) }
        // Hub points alone keep their reply order; ties among them are handled the same way, so a point pending
        // elsewhere in the day never changes what an earlier instant draws.
        guard !extra.isEmpty else { return breakingTies(hubPoints) }
        let sorted = (hubPoints + extra).enumerated().sorted { a, b in
            if a.element.timestamp != b.element.timestamp { return a.element.timestamp < b.element.timestamp }
            if a.element.source.priority != b.element.source.priority { return a.element.source.priority < b.element.source.priority }
            // A pending Watch copy of a hub point goes first: a privacy gap carrier re-queued after the hub
            // acknowledged it carries the break, which must cut the line before the hub copy, not after it.
            let aPending = a.offset >= hubPoints.count
            if aPending != (b.offset >= hubPoints.count) { return aPending }
            return a.offset < b.offset
        }.map(\.element)
        return breakingTies(sorted)
    }

    /// Points of one source at one instant (fixes possibly from different Watch installs,
    /// which hub detail cannot tell apart) are reached together: the line into that instant starts at whichever
    /// comes first. A break any of them carries is copied to the first, so ordering never loses it.
    private static func breakingTies(_ points: [Point]) -> [Point] {
        var points = points
        var first = 0
        for index in points.indices.dropFirst() {
            let lead = points[first]
            if points[index].timestamp == lead.timestamp && points[index].source == lead.source {
                if points[index].breakBefore { points[first].breakBefore = true }
            } else {
                first = index
            }
        }
        return points
    }
}

extension Point {
    /// The point's time in whole milliseconds, the store's key.
    var milliseconds: Int64 { Int64((timestamp.timeIntervalSince1970 * 1000).rounded()) }
}
