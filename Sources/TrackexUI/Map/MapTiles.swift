import Foundation
import TrackexCore

/// When the all-time map draws from hub route tiles instead of stroking every loaded line.
///
/// The v1.1 benchmark (docs/perf/v11-bench.md) found the renderer, not the data, breaks first: a 5 km
/// city view draws in about 0.1 s at 100k points (7k vertices at level 3) but 0.6 s at 500k (35k)
/// and over a second at 1M, because every line of the history is walked. Tiles take over from 25,000
/// vertices on screen, about 350k points of history, before a view costs half a second.
public enum MapTileMode {
    public static let minimumVertices = 25_000

    /// True when `days` hold at least `minimumVertices` vertices.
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
    /// The phone's points not uploaded yet that the period filter selects, one track per day.
    public var visiblePending: [DayTrack] {
        let filter = filter
        return tileRefresh.pending.filter { filter.contains($0.date) }
    }

    /// True when the routes are drawn from hub tiles: a tile source that allows them (paired, no
    /// unconfirmed day deletion or undo), the hub's answer on screen (the saved copy, read while the
    /// hub is unreachable, is drawn locally with every deletion applied), the all-time period, glow
    /// colour (the tile payload carries no speed), and a history large enough to need it.
    public var drawsFromTiles: Bool {
        guard routeTiles != nil, tileRefresh.tilesAllowed, !isStale, filter.period == .allTime, !colourBySpeed
        else { return false }
        return MapTileMode.isLarge(visibleDays)
    }

    /// The days the glow overlay strokes itself: every visible day plus what is pending upload, or with
    /// tiles on, only `today` and what is pending, drawn on top of the tiles so nothing recorded is
    /// missing before its upload or before the tiles are revalidated.
    public func locallyDrawnDays(today: LocalDay?) -> [DayTrack] {
        guard drawsFromTiles else { return visibleDays + visiblePending }
        return visibleDays.filter { $0.date == today } + visiblePending
    }
}
