import Foundation
import Observation
import TrackexCore
import TrackexUI

/// The Days list's data: the complete, tombstone-filtered day index from `/days` (every day with points,
/// drawable or not), each day's simplified track for its thumbnail and the clip circles the map uses. A
/// refresh keeps known content on screen; an error never becomes an empty success. The tracks only give
/// thumbnails: a failed track read leaves the rows without them, never hides the index.
@MainActor
@Observable
final class DaysModel {
    enum Phase: Equatable {
        /// First load, nothing to show yet.
        case loading
        case ready
        /// Nothing could be read and nothing is saved.
        case failed
    }

    private(set) var phase: Phase = .loading
    private(set) var days: [DaySummary] = []
    private(set) var tracks: [LocalDay: DayTrack] = [:]
    /// Zones and deleted areas to clip out; nil while either source could not be read, so no thumbnail is
    /// drawn rather than one that may show a clipped crossing.
    private(set) var clipCircles: [ZoneCircle]?
    /// Each day's clipped thumbnail, built off the main thread once per change of tracks or circles.
    private(set) var thumbnails: [LocalDay: [ThumbnailFragment]] = [:]
    /// Where the shown snapshot came from; `.cache` means the saved days.
    private(set) var origin: HistoryOrigin?
    private(set) var fetchedAt: Date?
    private(set) var cacheCause: HistoryCacheCause?
    /// Bumped on every finished read, so VoiceOver can announce a change once.
    private(set) var revision = 0
    /// True when the last read ended while the phone knew it had no network path ("Offline").
    private(set) var offline = false

    private let history: any HistoryReading
    private let zones: (any ZoneStoring)?
    private let deletions: (any DeletionCoordinator)?
    private let isOffline: @MainActor () -> Bool
    private let today: @MainActor () -> LocalDay
    private var loading = false
    private var refreshQueued = false
    /// Days deleted here, and whether an area was, since the running read began: that read's reply may have
    /// been requested before the deletion and the hub may have confirmed it before pending deletions are read.
    private var deletedDuringRead: Set<LocalDay> = []
    private var areaDeletedDuringRead = false
    private var zoneCircles: [ZoneCircle] = []
    private var thumbnailGeneration = 0
    private var thumbnailTask: Task<Void, Never>?
    /// The tracks and circles `thumbnails` were built from.
    private var builtFrom: (tracks: [LocalDay: DayTrack], circles: [ZoneCircle])?

    init(
        history: any HistoryReading, zones: (any ZoneStoring)?, deletions: (any DeletionCoordinator)? = nil,
        isOffline: @escaping @MainActor () -> Bool = { NetworkPath.shared.isOffline },
        today: @escaping @MainActor () -> LocalDay = { DaysSummary.today() }
    ) {
        self.history = history
        self.zones = zones
        self.deletions = deletions
        self.isOffline = isOffline
        self.today = today
    }

    var months: [DaysMonth] { DaysMonth.groups(days) }

    func summary(today: LocalDay = DaysSummary.today()) -> DaysSummary { DaysSummary(days: days, today: today) }

    var isSaved: Bool { origin == .cache }

    /// The whole day index in one read and one saved copy, so a new year or decade never needs a window
    /// that was not saved. Every `LocalDay` lies in it.
    static let wholeIndex = (LocalDay(year: 1, month: 1, day: 1)!, LocalDay(year: 9999, month: 12, day: 31)!)

    /// For a hub from before whole-range reads (it refuses more than 3660 days): ten-year windows from 1970
    /// through the end of next year.
    static func olderHubWindows(today: LocalDay) -> [(LocalDay, LocalDay)] {
        guard let first = LocalDay(year: 1970, month: 1, day: 1), let last = LocalDay(year: today.year + 1, month: 12, day: 31)
        else { return [] }
        return DayRangeWindows.windows(from: first, to: last)
    }

    /// Reads the day index, the tracks and the clip circles. One read runs at a time; a call during a read
    /// queues one more read after it, because that read may have started before the change that asked.
    func load() async {
        guard !loading else {
            refreshQueued = true
            return
        }
        loading = true
        defer { loading = false }
        repeat {
            refreshQueued = false
            await readOnce()
        } while refreshQueued
    }

    /// The history changed somewhere (a deletion, a refresh on another tab): a local deletion leaves the
    /// shown snapshot at once, offline included, then everything is read again.
    func historyChanged(deletion target: DeletionTarget?) async {
        if let target { applyLocalDeletion(target) }
        await load()
    }

    /// Takes a locally deleted day out of the shown snapshot, or marks every figure as updating and redraws
    /// the thumbnails for a deleted area, before any read: the saved copy may not have the right key and the
    /// hub may be away. A read already running is told too, so it cannot publish the deleted day again.
    func applyLocalDeletion(_ target: DeletionTarget) {
        switch target {
        case let .day(date):
            if loading { deletedDuringRead.insert(date) }
            remove([date])
        case .area:
            if loading { areaDeletedDuringRead = true }
            days = days.map(Self.updating)
            dropThumbnails()
        }
        revision += 1
    }

    /// Follows the phone's zones for as long as the caller's task runs: a zone change drops the thumbnails
    /// at once and redraws them with the circles current when they are drawn. It never waits for a read,
    /// so the next change is taken at once.
    func followZones() async {
        guard let zones else { return }
        for await current in zones.updates() {
            let circles = current.map(\.circle)
            guard circles != zoneCircles else { continue }
            zoneCircles = circles
            dropThumbnails()
        }
    }

    /// Waits for the thumbnail build in progress, if any (tests).
    func thumbnailsSettled() async { await thumbnailTask?.value }

    // MARK: Reading

    private func readOnce() async {
        defer {
            // Read when the result arrives, so the wording matches the connection at that moment.
            offline = isOffline()
            revision += 1
        }
        deletedDuringRead = []
        areaDeletedDuringRead = false
        let index = await readIndex()
        let trackSet = try? await history.tracks(period: .all, level: MapSimplification.coarsest)
        // Read last, after every reply: a deletion made while they were out still applies.
        let pending = await pendingDeletions()
        let gone = pending.days.union(deletedDuringRead)
        let areaPending = pending.area || areaDeletedDuringRead
        guard let index else {
            remove(gone)
            if areaPending { days = days.map(Self.updating) }
            if phase != .ready { phase = .failed }
            rebuildThumbnails()
            return
        }
        days = index.value.filter { !gone.contains($0.date) }.map { areaPending ? Self.updating($0) : $0 }
        let shown = Set(days.map(\.date))
        if let trackSet {
            setTracks(Dictionary(trackSet.value.days.map { ($0.date, $0) }, uniquingKeysWith: { _, last in last })
                .filter { shown.contains($0.key) })
        } else {
            // The thumbnails already known stay, for the days still listed.
            setTracks(tracks.filter { shown.contains($0.key) })
        }
        origin = index.origin
        cacheCause = index.origin == .cache ? (index.cacheCause ?? .unreachable) : nil
        fetchedAt = index.fetchedAt
        phase = .ready
        // The circles may have changed with the history (a deletion confirmed, a zone saved elsewhere).
        rebuildThumbnails()
    }

    /// The whole index in one read; a hub that refuses the whole range is read in windows. Nil when any
    /// part failed: a missing window would make partial records.
    private func readIndex() async -> HistoryValue<[DaySummary]>? {
        do {
            return try await history.days(from: Self.wholeIndex.0, to: Self.wholeIndex.1)
        } catch HubError.rejected(let status, _, _) where status == 400 {
            var summaries: [DaySummary] = []
            var fetched: Date?
            var cause: HistoryCacheCause?
            var fromCache = false
            for (start, end) in Self.olderHubWindows(today: today()) {
                guard let value = try? await history.days(from: start, to: end) else { return nil }
                summaries += value.value
                fetched = min(fetched ?? value.fetchedAt, value.fetchedAt)
                if value.origin == .cache {
                    fromCache = true
                    cause = cause ?? value.cacheCause
                }
            }
            return HistoryValue(
                value: summaries, origin: fromCache ? .cache : .hub, fetchedAt: fetched ?? Date(), cacheCause: cause)
        } catch {
            return nil
        }
    }

    /// Days with a deletion not yet confirmed, and whether any area deletion is unconfirmed.
    private func pendingDeletions() async -> (days: Set<LocalDay>, area: Bool) {
        guard let deletions, let pending = try? await deletions.pending() else { return ([], false) }
        var days = Set<LocalDay>()
        var area = false
        for ticket in pending {
            switch ticket.target {
            case let .day(date): days.insert(date)
            case .area: area = true
            }
        }
        return (days, area)
    }

    private static func updating(_ day: DaySummary) -> DaySummary {
        var day = day
        day.figuresPending = true
        return day
    }

    private func remove(_ dates: Set<LocalDay>) {
        guard !dates.isEmpty else { return }
        days.removeAll { dates.contains($0.date) }
        setTracks(tracks.filter { !dates.contains($0.key) })
    }

    // MARK: Thumbnails

    private func setTracks(_ next: [LocalDay: DayTrack]) {
        guard next != tracks else { return }
        tracks = next
        thumbnails = thumbnails.filter { next[$0.key] != nil }
        rebuildThumbnails()
    }

    /// A privacy change: nothing drawn before it is shown again, and everything is drawn anew.
    private func dropThumbnails() {
        thumbnails = [:]
        builtFrom = nil
        rebuildThumbnails()
    }

    /// Redraws the thumbnails; a newer call supersedes this one.
    private func rebuildThumbnails() {
        thumbnailGeneration += 1
        let generation = thumbnailGeneration
        let previous = thumbnailTask
        thumbnailTask = Task { [weak self] in
            await previous?.value
            await self?.drawThumbnails(generation)
        }
    }

    /// Clips the tracks with the zone and deleted-area circles read now, not with any queued event, and
    /// publishes the result only while those circles are still the current ones; a circle read that fails
    /// draws nothing.
    private func drawThumbnails(_ generation: Int) async {
        while generation == thumbnailGeneration {
            let circles = await currentCircles()
            guard generation == thumbnailGeneration else { return }
            guard let circles else {
                clipCircles = nil
                thumbnails = [:]
                builtFrom = nil
                return
            }
            if circles != clipCircles {
                // A privacy change: no thumbnail clipped by the old circles is shown again.
                clipCircles = circles
                thumbnails = [:]
            }
            let tracks = tracks
            if let builtFrom, builtFrom.tracks == tracks, builtFrom.circles == circles { return }
            let built = await Task.detached(priority: .utility) {
                ThumbnailFragment.build(tracks, clipCircles: circles)
            }.value
            guard generation == thumbnailGeneration else { return }
            // The circles may have changed while clipping: publish only with the set current now.
            guard await currentCircles() == circles, generation == thumbnailGeneration, self.tracks == tracks else {
                continue
            }
            thumbnails = built
            builtFrom = (tracks, circles)
            return
        }
    }

    /// The deleted areas (and the history's zones) with the phone's zones, read now; nil when either fails.
    private func currentCircles() async -> [ZoneCircle]? {
        guard var circles = try? await history.clipCircles() else { return nil }
        if let zones {
            guard let current = try? await zones.zones() else { return nil }
            circles += current.map(\.circle)
        }
        var seen = Set<ZoneCircle>()
        return circles.filter { seen.insert($0).inserted }
    }
}
