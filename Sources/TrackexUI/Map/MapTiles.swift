import Foundation
import TrackexCore

/// When the all-time map draws from hub route tiles instead of stroking every loaded line.
///
/// The v1.1 benchmark (docs/perf/v11-bench.md) found the renderer, not the data, breaks first: a 5 km
/// city view draws in about 0.1 s at 100k points (7k vertices at level 3) but 0.6 s at 500k (35k)
/// and over a second at 1M, because every line of the history is walked. Tiles take over from 25,000
/// vertices at the coarsest level (level 3), about 350k points of history, before a view costs half a
/// second. The decision is made on the coarsest level whatever the zoom (`MapModel.historyIsLarge`), so
/// zooming never swaps the renderer: level 0 holds about eight times the vertices of level 3.
public enum MapTileMode {
    /// Vertices of the coarsest level's days from which tiles are drawn.
    public static let minimumVertices = 25_000

    /// True when `days` (the coarsest level's) hold at least `minimumVertices` vertices.
    public static func isLarge(_ days: [DayTrack]) -> Bool {
        var count = 0
        for day in days {
            for line in day.lines {
                count += line.coordinates.count
                if count >= minimumVertices { return true }
            }
        }
        return false
    }

    /// The phone's calendar day at `now`.
    public static func today(now: Date = Date(), calendar: Calendar = .current) -> LocalDay? {
        let parts = calendar.dateComponents([.year, .month, .day], from: now)
        guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
        return LocalDay(year: year, month: month, day: day)
    }
}

extension MapModel {
    /// The phone's points not uploaded yet, one track per day, without a day deleted on this phone after
    /// they were read (the same filter as `allDays`, so every draw and tap path drops it before the next
    /// refresh replaces them).
    public var visiblePending: [DayTrack] {
        withoutLocalDeletions(tileRefresh.pending, readAt: tileRefresh.deletionSequence)
    }

    /// True when the routes are drawn from hub tiles: a tile source that allows them (paired, no
    /// unconfirmed day deletion or undo), the hub's answer on screen or, while the hub cannot be reached,
    /// tiles in the cache (dropped whenever the deletions change, so they hold no deleted day; with
    /// nothing cached the saved copy is drawn locally), and a history large enough to need it (decided on
    /// the coarsest level, so the same at every zoom). An area deletion the hub has not confirmed holds
    /// tiles back as a day deletion does (tiles carry no times, so `PurgedArea.clip` cannot be applied to
    /// them); once confirmed, the cache is dropped and the hub's tiles no longer hold the purged points.
    /// Speed colour and tap-to-day come from the tiles (payload v2; a v1 tile from an older hub draws in the
    /// glow colour and its taps fall back to the loaded tracks). A hub without tiles (404) or without
    /// payload v2 (400) makes the tile source refuse tiles, so the map draws locally.
    public var drawsFromTiles: Bool {
        guard routeTiles != nil, tileRefresh.tilesAllowed, !isStale || tileRefresh.hasCache else { return false }
        return historyIsLarge
    }

    /// The days the glow overlay strokes itself: every loaded day plus what is pending upload, or with
    /// tiles on, only `today` and what is pending, drawn on top of the tiles so nothing recorded is
    /// missing before its upload or before the tiles are revalidated.
    public func locallyDrawnDays(today: LocalDay?) -> [DayTrack] {
        guard drawsFromTiles else { return allDays + visiblePending }
        return displayedDays(on: today) + visiblePending
    }

    /// The day under a tap: with tiles on, what the glow overlay strokes itself (today and pending) first,
    /// then the tiles under it (`RouteTileHitTest`, payload v2), then the loaded tracks (a v1 tile from an
    /// older hub carries no days, and a tile may not be loaded yet); otherwise the loaded and pending tracks.
    func tappedDay(at coordinate: Coordinate, toleranceMetres: Double) -> LocalDay? {
        guard drawsFromTiles, let routeTiles else {
            return MapHitTest.day(
                at: coordinate, toleranceMetres: toleranceMetres, in: allDays + visiblePending, clipCircles: clipCircles)
        }
        return MapHitTest.day(
            at: coordinate, toleranceMetres: toleranceMetres, in: locallyDrawnDays(today: MapTileMode.today()),
            clipCircles: clipCircles)
            ?? RouteTileHitTest.day(
                at: coordinate, toleranceMetres: toleranceMetres, tiles: routeTiles.cachedTile, clipCircles: clipCircles)
            ?? MapHitTest.day(at: coordinate, toleranceMetres: toleranceMetres, in: allDays, clipCircles: clipCircles)
    }
}
