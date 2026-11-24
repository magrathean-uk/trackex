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
    private var zoneCircles: [ZoneCircle]? = []
    private var historyCircles: [ZoneCircle]? = []
    private var thumbnailGeneration = 0
    private var thumbnailTask: Task<Void, Never>?

    /// The index starts in this year; earlier days are not expected from any source.
    static let firstIndexYear = 1990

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

    /// The day index's windows: whole decades from `firstIndexYear` through the decade after `today`'s day
    /// (UTC+14 can be a day ahead), each within the hub's 3660-day limit. The bounds never move with the
    /// date, so the saved copy of each window keeps its cache key from one day to the next.
    static func indexWindows(today: LocalDay) -> [(LocalDay, LocalDay)] {
        let lastYear = today.month == 12 && today.day == 31 ? today.year + 1 : today.year
        var result: [(LocalDay, LocalDay)] = []
        var year = firstIndexYear
        while year <= lastYear {
            if let start = LocalDay(year: year, month: 1, day: 1), let end = LocalDay(year: year + 9, month: 12, day: 31) {
                result.append((start, end))
            }
            year += 10
        }
        return result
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

    /// Takes a locally deleted day out of the shown snapshot, or clips a deleted area out of the
    /// thumbnails, before any read: the saved copy may not have the right key and the hub may be away.
    func applyLocalDeletion(_ target: DeletionTarget) {
        switch target {
        case let .day(date):
            remove([date])
        case let .area(circle):
            if historyCircles != nil, !(historyCircles ?? []).contains(circle) { historyCircles?.append(circle) }
            updateClipCircles()
        }
        revision += 1
    }

    /// Follows the phone's zones for as long as the caller's task runs: a new zone clips the thumbnails at
    /// once, then the history is read again.
    func followZones() async {
        guard let zones else { return }
        for await current in zones.updates() {
            let circles = current.map(\.circle)
            guard circles != zoneCircles else { continue }
            zoneCircles = circles
            updateClipCircles()
            await load()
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
        var summaries: [DaySummary] = []
        var cause: HistoryCacheCause?
        var fromCache = false
        var fetched: Date?
        var indexRead = true
        for (start, end) in Self.indexWindows(today: today()) {
            do {
                let value = try await history.days(from: start, to: end)
                summaries += value.value
                fetched = min(fetched ?? value.fetchedAt, value.fetchedAt)
                if value.origin == .cache {
                    fromCache = true
                    cause = cause ?? value.cacheCause
                }
            } catch {
                // A missing window would make partial records: keep what is shown, or fail.
                indexRead = false
                break
            }
        }
        let trackSet = try? await history.tracks(period: .all, level: MapSimplification.coarsest)
        await readClipCircles()
        let pendingDays = await pendingDeletedDays()
        guard indexRead else {
            remove(pendingDays)
            if phase != .ready { phase = .failed }
            return
        }
        days = summaries.filter { !pendingDays.contains($0.date) }
        let shown = Set(days.map(\.date))
        if let trackSet {
            setTracks(Dictionary(trackSet.value.days.map { ($0.date, $0) }, uniquingKeysWith: { _, last in last })
                .filter { shown.contains($0.key) })
        } else {
            // The thumbnails already known stay, for the days still listed.
            setTracks(tracks.filter { shown.contains($0.key) })
        }
        origin = fromCache ? .cache : .hub
        cacheCause = fromCache ? (cause ?? .unreachable) : nil
        fetchedAt = fetched
        phase = .ready
    }

    /// Zones from the zone store and deleted areas from the history; either failing leaves nil.
    private func readClipCircles() async {
        historyCircles = try? await history.clipCircles()
        if let zones {
            if let current = try? await zones.zones() { zoneCircles = current.map(\.circle) } else { zoneCircles = nil }
        }
        updateClipCircles()
    }

    private func pendingDeletedDays() async -> Set<LocalDay> {
        guard let deletions, let pending = try? await deletions.pending() else { return [] }
        return Set(pending.compactMap { ticket in
            if case let .day(date) = ticket.target { return date }
            return nil
        })
    }

    private func remove(_ dates: Set<LocalDay>) {
        guard !dates.isEmpty else { return }
        days.removeAll { dates.contains($0.date) }
        setTracks(tracks.filter { !dates.contains($0.key) })
    }

    // MARK: Thumbnails

    private func updateClipCircles() {
        let next: [ZoneCircle]?
        if let zoneCircles, let historyCircles {
            var seen = Set<ZoneCircle>()
            next = (zoneCircles + historyCircles).filter { seen.insert($0).inserted }
        } else {
            next = nil
        }
        guard next != clipCircles else { return }
        clipCircles = next
        // A privacy change: no thumbnail clipped by the old circles is shown again.
        thumbnails = [:]
        rebuildThumbnails()
    }

    private func setTracks(_ next: [LocalDay: DayTrack]) {
        guard next != tracks else { return }
        tracks = next
        thumbnails = thumbnails.filter { next[$0.key] != nil }
        rebuildThumbnails()
    }

    private func rebuildThumbnails() {
        thumbnailGeneration += 1
        let generation = thumbnailGeneration
        guard let circles = clipCircles else {
            thumbnails = [:]
            thumbnailTask = nil
            return
        }
        let tracks = tracks
        let previous = thumbnailTask
        thumbnailTask = Task { [weak self] in
            await previous?.value
            let built = await Task.detached(priority: .utility) {
                ThumbnailFragment.build(tracks, clipCircles: circles)
            }.value
            guard let self, self.thumbnailGeneration == generation else { return }
            self.thumbnails = built
        }
    }
}
