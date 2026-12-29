#if os(iOS) || os(macOS)
import Foundation
import TrackexCore

/// Which summary rows lead the Days list and which sit behind "More" (#302). One current-period row stays above the
/// newest days, so a short phone shows recent routes on the first screen; the other period and the three records
/// are one expansion away, never removed.
public struct DaysSummaryPlan: Equatable, Sendable {
    public enum Row: Hashable, Sendable {
        case thisMonth, thisYear, longest, fastest, streak
        /// The single row shown while an unconfirmed area deletion may still be counted in the figures.
        case updating
    }

    public let headline: [Row]
    public let more: [Row]

    public static func make(updating: Bool) -> DaysSummaryPlan {
        updating
            ? DaysSummaryPlan(headline: [.updating], more: [])
            : DaysSummaryPlan(headline: [.thisMonth], more: [.thisYear, .longest, .fastest, .streak])
    }
}

/// What a Days thumbnail tile shows (#302). A tile that is dark could mean geometry that has not arrived, a day
/// with no line to draw, or a route every part of which a zone or deleted area hides; each now looks different, and
/// none invents a path.
public enum DayThumbnailState: Equatable, Sendable {
    /// The routes are still being read.
    case loading
    /// The day's route, or the zones and deleted areas to cut out of it, could not be read: a blank tile.
    case unavailable
    /// Read, and the day has no line of two points to draw.
    case noLine
    /// Read, and every part of the route lies inside a zone or deleted area.
    case hidden
    /// The whole route is drawn.
    case drawn
    /// Drawn, with some of the route cut out by a zone or deleted area.
    case clipped

    /// `content` is nil for a day whose geometry has not been prepared; `geometryUnavailable` says that it could not be.
    public static func resolve(
        content: DayThumbnailContent?, geometryPending: Bool, geometryUnavailable: Bool = false
    ) -> DayThumbnailState {
        if let content { return content.state }
        if geometryPending { return .loading }
        return geometryUnavailable ? .unavailable : .noLine
    }
}

/// One day's prepared thumbnail: the visible fragments, and whether clipping took any of the route away.
public struct DayThumbnailContent: Sendable, Hashable {
    public let fragments: [ThumbnailFragment]
    /// True when a zone or deleted area removed some or all of the day's route.
    public let clipped: Bool

    public init(fragments: [ThumbnailFragment], clipped: Bool) {
        self.fragments = fragments
        self.clipped = clipped
    }

    public var state: DayThumbnailState {
        if !fragments.isEmpty { return clipped ? .clipped : .drawn }
        return clipped ? .hidden : .noLine
    }
}

extension ThumbnailFragment {
    /// Every day's thumbnail content, for building off the main thread. Unlike `build`, a day with nothing visible
    /// has an entry, saying whether that is because there was no line to draw or because clipping hid it.
    public static func buildContent(
        _ tracks: [LocalDay: DayTrack], clipCircles: [ZoneCircle]
    ) -> [LocalDay: DayThumbnailContent] {
        tracks.mapValues { content(of: $0, clipCircles: clipCircles, alreadyClipped: false) }
    }

    /// As `build(_:fetchedAt:dayFetchedAt:clipCircles:purgedAreas:)`, with content for every day.
    public static func buildContent(
        _ tracks: [LocalDay: DayTrack], fetchedAt: Date, dayFetchedAt: [LocalDay: Date] = [:], clipCircles: [ZoneCircle],
        purgedAreas: [PurgedArea]
    ) -> [LocalDay: DayThumbnailContent] {
        let purged = PurgedArea.clip(Array(tracks.values), fetchedAt: fetchedAt, dayFetchedAt: dayFetchedAt, areas: purgedAreas)
        var result: [LocalDay: DayThumbnailContent] = [:]
        for track in purged {
            // A deleted area that cut the track counts as clipping, though the cut happened before the circles.
            result[track.date] = content(
                of: track, clipCircles: clipCircles,
                alreadyClipped: tracks[track.date].map { drawableRuns($0) != drawableRuns(track) } ?? false)
        }
        // A track the areas took away whole is no longer among them: its day is hidden if it had a line to draw.
        for (date, track) in tracks where result[date] == nil {
            result[date] = DayThumbnailContent(fragments: [], clipped: !drawableRuns(track).isEmpty)
        }
        return result
    }

    /// What a tile can draw of `track`, in order: its lines of two points or more. The circles a line carries for the
    /// map's renderer (`cutAt`) are left out, as an area that only comes near a line takes nothing of it away.
    private static func drawableRuns(_ track: DayTrack) -> [[Coordinate]] {
        track.lines.map(\.coordinates).filter { $0.count >= 2 }
    }

    private static func content(of track: DayTrack, clipCircles: [ZoneCircle], alreadyClipped: Bool) -> DayThumbnailContent {
        let (pieces, clipped) = clippedFragments(track, clipCircles: clipCircles)
        return DayThumbnailContent(fragments: pieces, clipped: clipped || alreadyClipped)
    }
}
#endif
