import Foundation
import TrackexCore

/// When the all-time map draws from hub route tiles instead of stroking every loaded line.
///
/// The v1.1 benchmark (docs/perf/v11-bench.md) found the renderer, not the data, breaks first: a 5 km
/// city view draws in about 0.1 s at 100k points (7k vertices at level 3) but 0.6 s at 500k (35k)
/// and over a second at 1M, because every line of the history is walked. Tiles take over from 25,000
/// vertices at the coarsest level (level 3), about 350k points of history, before a view costs half a
/// second. The decision is made on the coarsest level whatever the zoom (`MapModel.historyIsLarge`), so
/// zooming never swaps the renderer: level 0 holds about eight times the vertices of level 3. With the hub's
/// tile summary the same threshold is applied to its level-3 vertex count, so no whole-history read is needed.
public enum MapTileMode {
    /// Vertices of the coarsest level's days from which tiles are drawn.
    public static let minimumVertices = 25_000
    /// Hub points from which tiles are drawn whatever the summary's vertices say (about 25,000 level-3
    /// vertices' worth): a history the hub is still warming (just migrated) counts few vertices but is large.
    public static let minimumPoints = 350_000
    /// The most level-3 vertices of whole history the map reads to draw locally while tiles are off for a large
    /// history (a deletion the hub has not confirmed): about 16 MiB on the wire. Past it only the current year
    /// is read until tiles return. Estimated from the summary as the larger of its vertices and its points / 14
    /// (level 3 keeps about one vertex in 14 points).
    public static let maxLocalVertices = 1_000_000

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

    /// The Gregorian hub date at `now` in the phone's time zone.
    public static func today(now: Date = Date(), calendar: Calendar = .current) -> LocalDay? {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let parts = gregorian.dateComponents([.year, .month, .day], from: now)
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

    /// Whether the history is large enough for tiles: from the hub's tile summary (its level-3 vertices) when
    /// known, otherwise from the coarsest level (`coarsestIsLarge`). The same at every zoom either way.
    var historyIsLarge: Bool {
        if let summary = tileRefresh.summary {
            return summary.vertices >= MapTileMode.minimumVertices || summary.points >= MapTileMode.minimumPoints
        }
        return coarsestIsLarge
    }

    /// True while a hub with tiles and the summary has a large history but tiles are off (a deletion the hub has
    /// not confirmed): the map then draws locally from the coarsest level only, never a finer whole-history
    /// level, and only the current year when the whole history is past `MapTileMode.maxLocalVertices`.
    var boundsLocalHistory: Bool {
        guard routeTiles != nil, tileRefresh.summary != nil, !drawsFromTiles else { return false }
        return historyIsLarge
    }

    /// The level to draw from: the coarsest while tiles draw the routes (a finer whole-history level
    /// would cost memory and main-actor time for nothing) or are off for a large history (`boundsLocalHistory`),
    /// otherwise the level the zoom asks for. Read
    /// again after every await that follows its use, because the tile answer can change meanwhile.
    var wantedLevel: Int { drawsFromTiles || boundsLocalHistory ? MapSimplification.coarsest : requestedLevel }

    /// The period to read at `wantedLevel`: only today while tiles draw the routes and the tile summary is
    /// known (it gives the decision and the fit, and tiles give the rest); the current year while tiles are off
    /// for a history past `MapTileMode.maxLocalVertices`; otherwise the whole history.
    var wantedPeriod: TrackPeriod {
        if boundsLocalHistory, let summary = tileRefresh.summary,
           max(summary.vertices, summary.points / 14) > MapTileMode.maxLocalVertices,
           let today = MapTileMode.today(now: now()) {
            return .year(today.year)
        }
        guard drawsFromTiles, tileRefresh.summary != nil, let today = MapTileMode.today(now: now()) else { return .all }
        return .day(today)
    }

    /// A level read for a period.
    struct Slot: Equatable {
        var level: Int
        var period: TrackPeriod
    }

    var wantedSlot: Slot { Slot(level: wantedLevel, period: wantedPeriod) }

    /// True when `level` holds `period` (a level read for today alone does not stand in for the history).
    func holds(_ slot: Slot) -> Bool { loaded[slot.level]?.value.period == slot.period }

    /// The summary's box around the whole history while the routes are drawn from tiles and the hub sent one
    /// (the view's first fit); nil otherwise, when the fit walks the loaded days.
    public var tileSummaryBounds: RouteTileSummary.Bounds? {
        drawsFromTiles ? tileRefresh.summary?.bounds : nil
    }

    /// The recorded days the map knows of: the tile summary's days while the routes are drawn from tiles with
    /// it (`allDays` then holds today alone; a day deleted on this phone holds tiles back until the hub confirms
    /// it, and then the summary no longer lists it), otherwise the loaded days.
    public var recordedDayCount: Int {
        guard drawsFromTiles, let summary = tileRefresh.summary else { return allDays.count }
        return summary.days.count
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
        let loadedNearTap = daysNear(coordinate, toleranceMetres: toleranceMetres)
        guard drawsFromTiles, let routeTiles else {
            return MapHitTest.day(
                at: coordinate, toleranceMetres: toleranceMetres, in: loadedNearTap + visiblePending, clipCircles: clipCircles)
        }
        return MapHitTest.day(
            at: coordinate, toleranceMetres: toleranceMetres, in: locallyDrawnDays(today: MapTileMode.today()),
            clipCircles: clipCircles)
            ?? RouteTileHitTest.day(
                at: coordinate, toleranceMetres: toleranceMetres, tiles: routeTiles.cachedTile, clipCircles: clipCircles)
            ?? MapHitTest.day(at: coordinate, toleranceMetres: toleranceMetres, in: loadedNearTap, clipCircles: clipCircles)
    }

    /// The displayed level's lines that can be within `toleranceMetres` of `coordinate` (M4: from the level's tap
    /// index, not a scan of every vertex), deleted days left out as in `allDays`; every day when there is no index.
    private func daysNear(_ coordinate: Coordinate, toleranceMetres: Double) -> [DayTrack] {
        guard let displayedLevel, let set = loaded[displayedLevel] else { return [] }
        guard let index = hitIndex[displayedLevel] else { return allDays }
        return withoutLocalDeletions(
            index.candidates(at: coordinate, toleranceMetres: toleranceMetres), readAt: set.deletionSequence)
    }

    /// Opens the day of the line under a tap, if there is one.
    @discardableResult
    public func open(at coordinate: Coordinate, toleranceMetres: Double) -> LocalDay? {
        let day = MapPerf.measure(.mainPrep) { tappedDay(at: coordinate, toleranceMetres: toleranceMetres) }
        if let day { openedDay = day }
        return day
    }
}
