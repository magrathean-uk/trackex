import Foundation
import TrackexCore

/// What the map knows about how much of the history it has finished loading (#292). It is separate from the
/// upload state: an empty outbox never makes the map complete, and a visible pending route is content.
extension MapModel {
    /// The scope of the level on screen.
    var freshnessScope: HistoryFreshness.Scope {
        drawsFromTiles || routesHeldForTiles ? .todayWithTiles : .wholeHistory
    }

    /// The tile summary says the hub has days it has not built yet while the routes draw from tiles.
    var hubStillBuilding: Bool { drawsFromTiles && (tileRefresh.summary?.cold ?? 0) > 0 }

    /// Routes older than today are neither loaded nor drawn from tiles: the tiles are held back, or have just turned off
    /// and the whole history is still to be read. Today's answer then says nothing about the other days.
    func olderRoutesMissing(_ value: HistoryValue<TrackSet>) -> Bool {
        routesHeldForTiles || (value.value.period != .all && !drawsFromTiles)
    }

    /// Rebuilds `displayedFreshness` from the level on screen and the coverage flags, so Settings and the map
    /// notice read the same answer. Called wherever one of them changes.
    func syncFreshness() {
        guard let displayedLevel, let value = loaded[displayedLevel] else { return }
        displayedFreshness = HistoryFreshness(
            origin: value.origin, fetchedAt: value.fetchedAt, cause: value.cacheCause,
            partialReply: value.incomplete || hubStillBuilding || olderRoutesMissing(value),
            refreshFailed: refreshFailedOverContent, tilesMissing: tilesMissing, lastConfirmedAt: lastConfirmedAt,
            scope: freshnessScope)
    }

    /// The tile layer reports after a load whether a tile that should draw is still missing (a partial tile waiting
    /// for its retry, or one that failed). A tile still arriving is not missing: the layer reports only once the
    /// load has finished, so ordinary arrival never raises the notice.
    public func noteTileCoverage(missing: Bool) {
        guard tilesMissing != missing else { return }
        tilesMissing = missing
        syncFreshness()
    }

    /// Days with a route the owner can see: the recorded days plus pending ones not already counted. Pending
    /// routes are content (they are drawn), so they count here although `recordedDayCount` does not.
    public var visibleDayCount: Int {
        let pending = Set(visiblePending.map(\.date))
        guard !pending.isEmpty else { return recordedDayCount }
        guard drawsFromTiles, tileRefresh.summary != nil else {
            return Set(allDays.map(\.date)).union(pending).count
        }
        // With tiles, the summary lists the recorded days; a pending day it does not list adds one.
        return recordedDayCount + pending.subtracting(tileRefresh.summary?.days ?? []).count
    }

    /// `visibleDayCount` as it may be said aloud: nil while older routes are held back, when the loaded days are
    /// today's alone and counting them would pass for the whole history.
    public var spokenDayCount: Int? { routesHeldForTiles ? nil : visibleDayCount }

    /// True only when the hub has confirmed there is nothing to draw: no recorded day, no visible pending route,
    /// and a complete answer. Anything less is held or still loading, never "empty".
    public var isConfirmedEmpty: Bool {
        guard case .ready = phase, rulesConfirmed, visibleDayCount == 0 else { return false }
        return displayedFreshness?.isConfirmedComplete == true
    }

    /// The compact notice for a map that is showing something it cannot vouch for: nil when complete. One
    /// sentence, with Try Again whenever a read can help. Recovery holds and the rules notice come before it.
    public var coverageNotice: (caption: String, retry: Bool)? {
        guard case .ready = phase, !isStale, !loadFailed, let freshness = displayedFreshness else { return nil }
        switch freshness.uncertainty {
        case .refreshFailed?:
            return ("Map may be out of date. The last refresh failed.", true)
        case .partialReply?:
            return ("Some days are still loading, so routes may be missing.", true)
        case .tilesMissing?:
            return ("Some routes have not loaded yet.", true)
        case .savedCopy?, nil:
            return nil
        }
    }
}
