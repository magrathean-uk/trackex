import Foundation
import TrackexCore

/// When the all-time map draws from hub route tiles instead of stroking every loaded line (M1).
///
/// Tiles are the only all-time path above a small local budget: 12,000 vertices at the coarsest level (level 3),
/// about 170,000 points of history, the order of the raw-line budget the reference map keeps (12,000 points).
/// The v1.1 benchmark (docs/perf/v11-bench.md) found the local path walks every line for every MapKit tile:
/// 0.1 s a city view at 7k vertices, 0.6 s at 35k, over a second at 1M points. Below the budget the phone strokes
/// the lines itself (no hub round trip, finer levels as the zoom asks); above it the routes come from tiles alone,
/// and when tiles are held back (a deletion the hub has not confirmed) or cannot be fetched, the map draws the
/// tiles it has (fallback tiles, `RouteTileHitTest.plan`) or nothing, with a quiet notice, never the local path.
/// The decision is made on the coarsest level whatever the zoom (`MapModel.historyIsLarge`), so zooming never
/// swaps the renderer. With the hub's tile summary the budget is applied to its level-3 vertex count.
public enum MapTileMode {
    /// The local budget: vertices of the coarsest level's days from which tiles are drawn.
    public static let minimumVertices = 12_000
    /// Hub points from which tiles are drawn whatever the summary's vertices say (12,000 level-3 vertices'
    /// worth, level 3 keeping about one vertex in 14 points): a history the hub is still warming (just migrated)
    /// counts few vertices but is large.
    public static let minimumPoints = 168_000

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
        guard rulesConfirmed else { return [] }
        return withoutLocalDeletions(tileRefresh.pending, readAt: tileRefresh.deletionSequence)
    }

    /// True when the routes are drawn from hub tiles: a tile source that allows them (paired, no unconfirmed day
    /// deletion or undo) and a history above the local budget (decided on the coarsest level, so the same at every
    /// zoom). While the hub cannot be reached the tiles in memory and on disk are drawn (fallback tiles; the cache
    /// is dropped whenever the deletions change, so it holds no deleted day), never the local path (M1). An area
    /// deletion the hub has not confirmed holds tiles back as a day deletion does (tiles carry no times, so
    /// `PurgedArea.clip` cannot be applied to them); once confirmed, the cache is dropped and the hub's tiles no
    /// longer hold the purged points. Speed colour and tap-to-day come from the tiles (payload v2; a v1 tile from
    /// an older hub draws in the glow colour and its taps fall back to the loaded tracks). A hub without tiles
    /// (404) or without payload v2 (400) sends no tile summary and makes the source refuse tiles, so the map draws
    /// locally: there is nothing else to draw.
    public var drawsFromTiles: Bool {
        guard routeTiles != nil, tileRefresh.tilesAllowed else { return false }
        guard !isStale || tileRefresh.hasCache || tileRefresh.summary != nil else { return false }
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

    /// True while a hub with tiles and the summary has a history above the local budget but tiles are held back
    /// (a deletion the hub has not confirmed): the routes of the history are not drawn at all until tiles return,
    /// only today's and the pending points (M1: never the local path above the budget), and the map says so
    /// quietly (`MapRoot`).
    public var routesHeldForTiles: Bool {
        guard routeTiles != nil, tileRefresh.summary != nil, !drawsFromTiles else { return false }
        return historyIsLarge
    }

    /// The level to draw from: the level the zoom asks for, except for a whole-history read while tiles draw the
    /// routes or are held back, which stays at the coarsest (a finer one would cost memory and main-actor time for
    /// nothing). Today alone is small and stroked over the tiles, so it follows the zoom as they do. Read
    /// again after every await that follows its use, because the tile answer can change meanwhile.
    var wantedLevel: Int {
        (drawsFromTiles || routesHeldForTiles) && wantedPeriod == .all ? MapSimplification.coarsest : requestedLevel
    }

    /// The period to read at `wantedLevel`: only today while tiles draw the routes or are held back and the tile
    /// summary is known (it gives the decision and the fit, and tiles give the rest); otherwise the whole history.
    var wantedPeriod: TrackPeriod {
        guard drawsFromTiles || routesHeldForTiles, tileRefresh.summary != nil,
              let today = MapTileMode.today(now: now()) else { return .all }
        return .day(today)
    }

    /// A level read for a period.
    struct Slot: Hashable {
        var level: Int
        var period: TrackPeriod
    }

    /// A slot being read, and the recovery epoch it was asked for in.
    struct PendingRead: Hashable {
        var recoveryEpoch: Int
        var slot: Slot
    }

    var wantedSlot: Slot { Slot(level: wantedLevel, period: wantedPeriod) }

    /// True when `level` holds `period` (a level read for today alone does not stand in for the history).
    func holds(_ slot: Slot) -> Bool { loaded[slot.level]?.value.period == slot.period }

    /// True when a read of `slot` ends after the wanted period has arrived at its level: a level holds one period, and
    /// the late answer for the other one must not replace it.
    func isOvertaken(_ slot: Slot) -> Bool {
        slot.period != wantedPeriod && holds(Slot(level: slot.level, period: wantedPeriod))
    }

    /// True while the wanted slot is being read and `slot` was asked for another period.
    func isBeingReplaced(_ slot: Slot) -> Bool {
        slot.period != wantedPeriod && inFlight.contains(PendingRead(recoveryEpoch: recoveryEpoch, slot: wantedSlot))
    }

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
    /// tiles on or held back above the local budget, only `today` and what is pending, drawn on top of the tiles so nothing recorded is
    /// missing before its upload or before the tiles are revalidated.
    public func locallyDrawnDays(today: LocalDay?) -> [DayTrack] {
        guard rulesConfirmed else { return [] }
        guard drawsFromTiles || routesHeldForTiles else { return allDays + visiblePending }
        return displayedDays(on: today) + visiblePending
    }

    /// The days whose hub copy in the tiles is not drawn because the glow overlay strokes them itself (#299): with
    /// tiles on, today's loaded lines, which the tiles hold too once uploaded, so the same ink is never drawn twice
    /// and a stroke twice as heavy. Only their own visit goes: a road earlier days travelled too keeps those visits
    /// under today's line (`RouteTileGeometry.drawnVisits`). Pending days are not in it: their uploaded part exists
    /// only in the tiles.
    public func hubCopiesHidden(today: LocalDay?) -> Set<LocalDay> {
        guard drawsFromTiles, rulesConfirmed else { return [] }
        return Set(displayedDays(on: today).filter { $0.lines.contains { $0.coordinates.count >= 2 } }.map(\.date))
    }

    /// The day under a tap: with tiles on, the nearest visible line of what the glow overlay strokes itself (today
    /// and pending) and the tiles under it (`RouteTileHitTest`, payload v2) compared together, and only when neither
    /// has one the loaded tracks (a v1 tile from an older hub carries no days, and a tile may not be loaded yet);
    /// otherwise the loaded and pending tracks.
    func tappedDay(at coordinate: Coordinate, toleranceMetres: Double) -> LocalDay? {
        guard rulesConfirmed else { return nil }
        let loadedNearTap = daysNear(coordinate, toleranceMetres: toleranceMetres)
        guard drawsFromTiles, let routeTiles else {
            return MapHitTest.day(
                at: coordinate, toleranceMetres: toleranceMetres, in: loadedNearTap + visiblePending, clipCircles: clipCircles)
        }
        // One choice across the layers (#296): the nearest visible line within the tolerance wins whichever layer
        // draws it, in metres on the same plane, and near ties keep the newest day. Per layer only each day's
        // nearest distance is kept, so the work follows the lines and tiles under the tap, not the history.
        let today = MapTileMode.today()
        let drawn = MapHitTest.hits(
            at: coordinate, toleranceMetres: toleranceMetres, in: locallyDrawnDays(today: today), clipCircles: clipCircles)
            + RouteTileHitTest.hits(
                at: coordinate, toleranceMetres: toleranceMetres, tiles: routeTiles.cachedTile, clipCircles: clipCircles,
                hiding: hubCopiesHidden(today: today))
        if let day = MapHitTest.choose(drawn, toleranceMetres: toleranceMetres) { return day }
        return MapHitTest.day(at: coordinate, toleranceMetres: toleranceMetres, in: loadedNearTap, clipCircles: clipCircles)
    }

    /// The displayed level's lines that can be within `toleranceMetres` of `coordinate` (M4: from the level's tap
    /// index, not a scan of every vertex), deleted days left out as in `allDays`; every day when there is no index.
    private func daysNear(_ coordinate: Coordinate, toleranceMetres: Double) -> [DayTrack] {
        guard rulesConfirmed, let displayedLevel, let set = loaded[displayedLevel] else { return [] }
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
