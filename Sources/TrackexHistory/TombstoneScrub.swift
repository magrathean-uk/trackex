import Foundation
import TrackexCore
import TrackexStore

/// Applies the phone's permanent tombstones to history replies (interface 8). Every function is
/// idempotent, so cached pages can be scrubbed again on every read as tombstones accumulate.
///
/// Day detail points carry timestamps, so a point is dropped exactly when a tombstone covers it
/// (`PointSink`'s rule). Day summaries and track lines carry no timestamps; they are judged by the
/// time their request was sent: a tombstone applies unless the hub confirmed the deletion before
/// that request, in which case the reply already reflects it and anything it shows was recorded later.
struct TombstoneScrub: Sendable {
    let tombstones: [HistoryTombstone]
    /// Keys an import undo removed (DEC-060), by timestamp and source; only day detail carries keys.
    let undone: [UndoneID: HistoryUndoneKey]

    struct UndoneID: Hashable {
        let milliseconds: Int64
        let source: PointSource
    }

    init(tombstones: [HistoryTombstone], undone: [HistoryUndoneKey] = []) {
        self.tombstones = tombstones
        self.undone = Dictionary(
            undone.map { (UndoneID(milliseconds: $0.milliseconds, source: $0.source), $0) }, uniquingKeysWith: { a, _ in a })
    }

    // MARK: Days list

    func days(_ original: PageRecord<DaySummaryRecord>) -> PageRecord<DaySummaryRecord> {
        var page = original
        page.items.removeAll { hidesDay($0.date, requestedAt: page.requestedAt) }
        return Self.untaggedIfChanged(page, from: original)
    }

    // MARK: Track pages

    func tracks(_ original: PageRecord<DayTrackRecord>) -> PageRecord<DayTrackRecord> {
        var page = original
        page.items = page.items.compactMap { track in
            guard !hidesDay(track.date, requestedAt: page.requestedAt) else { return nil }
            let circles = areaClips(for: track.date, requestedAt: page.requestedAt)
            guard !circles.isEmpty else { return track }
            var clipped = track
            clipped.lines = track.lines.flatMap { line in
                line.value.clipped(outside: circles).map(TrackLineRecord.init)
            }
            return clipped.lines.isEmpty ? nil : clipped
        }
        return Self.untaggedIfChanged(page, from: original)
    }

    /// A page the scrub changed is no longer the body its `ETag` names. Without the tag the next read fetches it
    /// whole, so a 304 never confirms a page with a day missing that the hub shows again (DEC-064).
    private static func untaggedIfChanged<Item: Equatable>(
        _ page: PageRecord<Item>, from original: PageRecord<Item>
    ) -> PageRecord<Item> {
        guard page.items != original.items else { return page }
        var page = page
        page.etag = nil
        return page
    }

    /// Circles of area tombstones that clip `day`: the day can hold points older than `deleted_at`
    /// (it starts before `deleted_at` at the latest possible offset, UTC+14) and the hub had not
    /// confirmed the deletion when the request was sent.
    func areaClips(for day: LocalDay, requestedAt: Date) -> [ZoneCircle] {
        tombstones.compactMap { tombstone in
            guard case let .area(circle) = tombstone.target,
                  tombstone.applies(toReplyRequestedAt: requestedAt),
                  day <= Self.latestDay(of: tombstone.deletedAt)
            else { return nil }
            return circle
        }
    }

    private func hidesDay(_ day: LocalDay, requestedAt: Date) -> Bool {
        tombstones.contains { $0.target == .day(day) && $0.applies(toReplyRequestedAt: requestedAt) }
    }

    /// The local date of `instant` at UTC+14, the latest local date any device can have there.
    static func latestDay(of instant: Date) -> LocalDay { PurgedArea.latestDay(of: instant) }

    // MARK: Day detail

    /// Drops every covered point, in reply order across all pages. Like the hub's delete-area
    /// (interface 5), the next remaining point of the same source after a dropped one gets
    /// `break_before`, as does one whose raw edge from its predecessor crosses a deleted circle
    /// while both are older than that circle's `deleted_at`, so no line is drawn through it.
    ///
    /// Kept points next to a cut are flagged (`cutBefore`, `cutAfter`), so the Day screen can tell an end made by
    /// the scrub from a real one (APP-01) and draw it flat (APP-06), even when both surviving ends lie on the same side.
    func detail(_ pages: [PageRecord<Point>]) -> [PageRecord<Point>] {
        var droppedBefore = Set<PointSource>()
        var previous: [PointSource: (page: Int, item: Int)] = [:]
        var result = pages
        for pageIndex in pages.indices {
            let page = pages[pageIndex]
            result[pageIndex].items = []
            for point in page.items {
                if tombstones.contains(where: { $0.covers(point) }) || isUndone(point, requestedAt: page.requestedAt) {
                    droppedBefore.insert(point.source)
                    if let at = previous[point.source] { result[at.page].items[at.item].cutAfter = true }
                    continue
                }
                var kept = point
                let before = previous[point.source].map { result[$0.page].items[$0.item] }
                if droppedBefore.remove(point.source) != nil || crossesDeletedArea(from: before, to: point) {
                    kept.breakBefore = true
                    kept.cutBefore = true
                    if let at = previous[point.source] { result[at.page].items[at.item].cutAfter = true }
                }
                previous[point.source] = (pageIndex, result[pageIndex].items.count)
                result[pageIndex].items.append(kept)
            }
        }
        return result
    }

    /// The point's key was removed by an import undo that the hub had not confirmed when the page was
    /// requested (a later reply that still holds it holds a point the hub kept for another import).
    private func isUndone(_ point: Point, requestedAt: Date) -> Bool {
        let milliseconds = Int64((point.timestamp.timeIntervalSince1970 * 1000).rounded())
        guard !undone.isEmpty, let key = undone[UndoneID(milliseconds: milliseconds, source: point.source)] else { return false }
        return key.applies(toReplyRequestedAt: requestedAt)
    }

    /// Points the phone has not uploaded yet, minus any a tombstone covers.
    func pending(_ points: [Point]) -> [Point] {
        points.filter { point in !tombstones.contains { $0.covers(point) } }
    }

    func crossesDeletedArea(from previous: Point?, to point: Point) -> Bool {
        guard let previous else { return false }
        return tombstones.contains { tombstone in
            guard case let .area(circle) = tombstone.target,
                  previous.timestamp < tombstone.deletedAt, point.timestamp < tombstone.deletedAt
            else { return false }
            return CircleClip.crosses(from: previous.coordinate, to: point.coordinate, circle: circle)
        }
    }
}
