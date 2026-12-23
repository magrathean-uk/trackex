import Foundation
import Observation
import TrackexCore
import TrackexUI

/// The Days list's data: the complete, tombstone-filtered day index from `/days` (every day with points,
/// drawable or not), each day's simplified track for its thumbnail and the clip circles the map uses. A
/// refresh keeps known content on screen; an error never becomes an empty success. The tracks only give
/// thumbnails: a failed track read leaves the rows without them, never hides the index. A list-only model
/// (Settings > Delete a day or Export a day) reads the index alone: no tracks, clip circles or thumbnails.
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
    /// When each shown track was read: a deleted area the hub had not confirmed by then is cut out of it. Kept per
    /// day, so a fresh route is never clipped by a purge an older saved route predates.
    private var trackReadAt: [LocalDay: Date] = [:]
    /// Each day's clipped thumbnail, built off the main thread once per change of tracks, circles or areas.
    private(set) var thumbnailContent: [LocalDay: DayThumbnailContent] = [:]
    var thumbnails: [LocalDay: [ThumbnailFragment]] {  // Days with fragments to draw; rows read `thumbnailContent`.
        thumbnailContent.compactMapValues { $0.fragments.isEmpty ? nil : $0.fragments }
    }
    /// Routes still being read or prepared: a tile without content is then waiting, not empty (#302).
    var geometryPending: Bool { tracksPending || thumbnailsPending }
    private(set) var tracksPending = false
    private(set) var thumbnailsPending = false
    /// The months of `days`, grouped once per index and not per thumbnail that arrives (#302).
    let monthsCache = MonthsCache()
    /// Where the shown snapshot came from; `.cache` means the saved days.
    private(set) var origin: HistoryOrigin?
    private(set) var fetchedAt: Date?
    private(set) var cacheCause: HistoryCacheCause?
    /// Bumped on every finished read, so VoiceOver can announce a change once.
    private(set) var revision = 0
    /// True when the last read ended while the phone knew it had no network path ("Offline").
    private(set) var offline = false
    private(set) var recoveryHeld = false

    private let history: any HistoryReading
    private let zones: (any ZoneStoring)?
    let deletions: (any DeletionCoordinator)?
    private let isOffline: @MainActor () -> Bool
    private let indexReader: DaysIndexReader
    private let log: (any DiagnosticsLog)?
    /// Rows only: the tracks are never read and no thumbnail is clipped or drawn.
    let listOnly: Bool
    private var loading = false
    private var refreshQueued = false
    /// Days deleted here, and whether an area was, since the running read began: that read's reply may have
    /// been requested before the deletion and the hub may have confirmed it before pending deletions are read.
    private var deletedDuringRead: Set<LocalDay> = []
    private var areaDeletedDuringRead = false
    private var zoneCircles: [ZoneCircle] = []
    private var thumbnailGeneration = 0
    private var thumbnailTask: Task<Void, Never>?
    /// The thumbnail geometry read, apart from the index read, so a slow one never holds the rows or a queued
    /// refresh (#179); a newer pass supersedes it. UInt64, never Int (arm64_32 watch).
    private var trackTask: Task<Void, Never>?
    private var trackGeneration: UInt64 = 0
    /// Each day's summary when its track was read: a row whose figures changed since needs its track again.
    private var trackedSummaries: [LocalDay: DaySummary] = [:]
    /// The deleted areas the shown thumbnails were clipped with.
    private var clipAreas: [PurgedArea] = []
    /// The tracks, their read time and the clip `thumbnails` were built from.
    private var builtFrom: Built?

    init(
        history: any HistoryReading, zones: (any ZoneStoring)?, deletions: (any DeletionCoordinator)? = nil,
        isOffline: @escaping @MainActor () -> Bool = { NetworkPath.shared.isOffline },
        today: @escaping @MainActor () -> LocalDay = { DaysSummary.today() },
        log: (any DiagnosticsLog)? = nil, listOnly: Bool = false
    ) {
        self.listOnly = listOnly
        indexReader = DaysIndexReader(history: history, today: today)
        self.log = log
        self.history = history
        self.zones = zones
        self.deletions = deletions
        self.isOffline = isOffline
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
        guard !listOnly, let zones else { return }
        for await current in zones.updates() {
            let circles = current.map(\.circle)
            guard circles != zoneCircles else { continue }
            zoneCircles = circles
            dropThumbnails()
        }
    }

    /// Waits for the geometry read and the thumbnail build in progress, if any (tests).
    func thumbnailsSettled() async {
        await trackTask?.value
        await thumbnailTask?.value
    }

    // MARK: Reading

    /// Rows first: a saved copy (when nothing is shown yet) and then the index are published as they arrive;
    /// the tracks, read after it on their own (`readTracks()`), only add thumbnails. Pending deletions are read
    /// after each reply, so a deletion made while it was out still applies.
    private func readOnce() async {
        defer {
            // Read when the result arrives, so the wording matches the connection at that moment.
            offline = isOffline()
            revision += 1
        }
        deletedDuringRead = []
        areaDeletedDuringRead = false
        let clock = ContinuousClock()
        let started = clock.now
        var saved: HistoryValue<[DaySummary]>?
        if phase != .ready, let copy = await indexReader.readSaved(), !copy.value.isEmpty {
            let pending = await pendingDeletions()
            publishRows(copy.value, gone: pending.days.union(deletedDuringRead), areaPending: pending.area || areaDeletedDuringRead)
            // Saved until the hub answers, so the notice shows while it is asked.
            origin = .cache
            cacheCause = copy.cacheCause ?? .unreachable
            fetchedAt = copy.fetchedAt
            saved = copy
        }
        let read = await indexReader.read()
        let index = read.value
        recoveryHeld = read.recoveryHeld
        let indexTime = clock.now - started
        let pending = await pendingDeletions()
        let gone = pending.days.union(deletedDuringRead)
        let areaPending = pending.area || areaDeletedDuringRead
        if let index {
            publishRows(index.value, gone: gone, areaPending: areaPending)
            origin = index.origin
            cacheCause = index.origin == .cache ? (index.cacheCause ?? .unreachable) : nil
            fetchedAt = index.fetchedAt
        } else if recoveryHeld {
            holdRecoveredDays()
        } else {
            keepRowsAfterFailedRead(gone: gone, areaPending: areaPending)
        }
        // The thumbnails already known stay, for the days still listed.
        let shown = Set(days.map(\.date))
        setTracks(tracks.filter { shown.contains($0.key) })
        // The circles may have changed with the history (a deletion confirmed, a zone saved elsewhere).
        if !listOnly && !recoveryHeld {
            rebuildThumbnails()
            readTracks()
        }
        let source = index.map { $0.origin == .cache ? "saved" : "hub" } ?? "failed"
        log?.record(DiagnosticsEvent(kind: .session, fields: [
            "event": .string("days_load"), "index_ms": .int(indexTime.wholeMilliseconds), "rows": .int(days.count),
            "index_from": .string(source), "saved_first": .bool(saved != nil), "windows": .bool(read.windows),
            "list_only": .bool(listOnly)
        ]))
    }

    /// Nothing could be read: the rows kept on screen are old, so they show the saved-copy notice, not the last hub read.
    private func keepRowsAfterFailedRead(gone: Set<LocalDay>, areaPending: Bool) {
        remove(gone)
        if areaPending { days = days.map(Self.updating) }
        if phase != .ready {
            phase = .failed
        } else {
            origin = .cache
            cacheCause = .unreachable
        }
    }

    private func holdRecoveredDays() {
        phase = .failed
        origin = nil
        cacheCause = nil
        fetchedAt = nil
        days = []
        trackGeneration &+= 1
        trackTask?.cancel()
        // The withdrawn tracks must be read again once the hold ends.
        trackedSummaries = [:]
        trackReadAt = [:]
    }

    /// The rows of an index, without the deleted days and with every figure updating while an area deletion is
    /// unconfirmed; the thumbnails already known stay for the days still listed.
    private func publishRows(_ index: [DaySummary], gone: Set<LocalDay>, areaPending: Bool) {
        days = index.filter { !gone.contains($0.date) }.map { areaPending ? Self.updating($0) : $0 }
        let shown = Set(days.map(\.date))
        setTracks(tracks.filter { shown.contains($0.key) })
        phase = .ready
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
        thumbnailContent = thumbnailContent.filter { next[$0.key] != nil }
        rebuildThumbnails()
    }

    /// A privacy change: nothing drawn before it is shown again, and everything is drawn anew.
    private func dropThumbnails() {
        thumbnailContent = [:]
        builtFrom = nil
        rebuildThumbnails()
    }

    /// Redraws the thumbnails; a newer call supersedes this one.
    private func rebuildThumbnails() {
        guard !listOnly else { return }
        thumbnailGeneration += 1
        let generation = thumbnailGeneration
        let previous = thumbnailTask
        thumbnailsPending = !tracks.isEmpty
        thumbnailTask = Task { [weak self] in
            await previous?.value
            await self?.drawThumbnails(generation)
            if let self, generation == self.thumbnailGeneration { thumbnailsPending = false }
        }
    }

    /// Clips the tracks with the zone circles and deleted areas read now, not with any queued event, and
    /// publishes the result only while those are still the current ones; a read that fails draws nothing.
    /// Tracks read before an area deletion lose its interior even after its zone is removed, as on the map.
    private func drawThumbnails(_ generation: Int) async {
        while generation == thumbnailGeneration {
            let clip = await currentClip()
            guard generation == thumbnailGeneration else { return }
            guard let clip else {
                clipCircles = nil
                thumbnailContent = [:]
                builtFrom = nil
                return
            }
            if clip.circles != clipCircles || clip.areas != clipAreas {
                // A privacy change: no thumbnail clipped by the old circles or areas is shown again.
                clipCircles = clip.circles
                clipAreas = clip.areas
                thumbnailContent = [:]
            }
            let tracks = tracks
            let readAt = trackReadAt
            let source = Built(tracks: tracks, readAt: readAt, clip: clip)
            if builtFrom == source { return }
            // A day without a read time is treated as read before every deletion, so every area cuts it.
            let built = await Task.detached(priority: .utility) {
                ThumbnailFragment.buildContent(
                    tracks, fetchedAt: .distantPast, dayFetchedAt: readAt, clipCircles: clip.circles, purgedAreas: clip.areas)
            }.value
            guard generation == thumbnailGeneration else { return }
            // The circles or areas may have changed while clipping: publish only with the set current now.
            guard await currentClip() == clip, generation == thumbnailGeneration, self.tracks == tracks,
                  trackReadAt == readAt
            else { continue }
            thumbnailContent = built
            builtFrom = source
            return
        }
    }

    /// The deleted areas (as circles, and with their deletion times) and the history's and the phone's zones,
    /// read now; nil when any read fails.
    private func currentClip() async -> Clip? {
        guard var circles = try? await history.clipCircles(), let areas = try? await history.purgedAreas() else { return nil }
        if let zones {
            guard let current = try? await zones.zones() else { return nil }
            circles += current.map(\.circle)
        }
        var seen = Set<ZoneCircle>()
        return Clip(circles: circles.filter { seen.insert($0).inserted }, areas: areas)
    }
}

// MARK: Thumbnail geometry

extension DaysModel {
    /// Reads the coarsest routes one year at a time, only for the years `yearsNeedingTracks` names, newest first,
    /// so no request spans the whole history and a refresh that changed nothing reads none (#179). Runs apart
    /// from the index read; the routes are applied together once every year has answered, to the days listed
    /// then. A newer pass supersedes this one.
    private func readTracks() {
        let years = Self.yearsNeedingTracks(days, readWith: trackedSummaries)
        guard !years.isEmpty else { return }
        trackGeneration &+= 1
        let generation = trackGeneration
        // The summaries the routes will stand for: read now, before the requests go out.
        let summaries = Dictionary(days.map { ($0.date, $0) }, uniquingKeysWith: { _, last in last })
        tracksPending = true
        let previous = trackTask
        trackTask = Task { [weak self] in
            await previous?.value
            guard let self, generation == self.trackGeneration else { return }
            defer { if generation == self.trackGeneration { self.tracksPending = false } }
            let clock = ContinuousClock()
            let started = clock.now
            var read: [LocalDay: DayTrack] = [:]
            var readYears: Set<Int> = []
            var covered: Set<Int> = []
            var readAt: [LocalDay: Date] = [:]
            for year in years {
                guard generation == self.trackGeneration,
                      let value = try? await self.history.tracks(period: .year(year), level: MapSimplification.coarsest)
                else { continue }
                for day in value.value.days where day.date.year == year {
                    read[day.date] = day
                    readAt[day.date] = value.dayFetchedAt[day.date] ?? value.fetchedAt
                }
                readYears.insert(year)
                // Only the hub's complete answer covers a year; a saved or partial one is asked for again.
                if value.origin == .hub, !value.incomplete { covered.insert(year) }
            }
            self.log?.record(DiagnosticsEvent(kind: .session, fields: ["event": .string("days_tracks"),
                "tracks_ms": .int((clock.now - started).wholeMilliseconds), "years": .int(years.count), "years_ok": .int(readYears.count)]))
            guard generation == self.trackGeneration, !readYears.isEmpty else { return }
            self.applyTracks(read, readAt: readAt, covered: covered, summaries: summaries)
        }
    }

    /// Applies `read` to the days listed now: a `covered` year's routes are replaced, another year's only updated,
    /// so a partial or saved answer never takes a thumbnail away. Each route keeps the time it was read.
    private func applyTracks(
        _ read: [LocalDay: DayTrack], readAt: [LocalDay: Date], covered: Set<Int>, summaries: [LocalDay: DaySummary]
    ) {
        let shown = Set(days.map(\.date))
        let kept = tracks.filter { !covered.contains($0.key.year) && shown.contains($0.key) && read[$0.key] == nil }
        var next = kept
        for (date, track) in read where shown.contains(date) { next[date] = track }
        for date in shown where covered.contains(date.year) { trackedSummaries[date] = summaries[date] }
        trackedSummaries = trackedSummaries.filter { shown.contains($0.key) }
        let times = trackReadAt.filter { kept[$0.key] != nil }.merging(readAt.filter { next[$0.key] != nil }) { _, new in new }
        let rebuild = next == tracks && times != trackReadAt
        trackReadAt = times
        if rebuild { rebuildThumbnails() }
        setTracks(next)
    }
}
