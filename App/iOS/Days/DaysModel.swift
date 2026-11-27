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
    /// When the shown tracks were read: a deleted area the hub had not confirmed by then is cut out of them.
    private var tracksFetchedAt: Date = .distantPast
    /// Each day's clipped thumbnail, built off the main thread once per change of tracks, circles or areas.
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

    var months: [DaysMonth] { DaysMonth.groups(days) }

    func summary(today: LocalDay = DaysSummary.today()) -> DaysSummary {
        DaysSummary(days: days, today: today, calendar: .current)
    }

    var isSaved: Bool { origin == .cache }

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

    /// Waits for the thumbnail build in progress, if any (tests).
    func thumbnailsSettled() async { await thumbnailTask?.value }

    // MARK: Reading

    /// Rows first: a saved copy (when nothing is shown yet) and then the index are published as they arrive;
    /// the tracks, read alongside, only add thumbnails. Pending deletions are read after each reply, so a
    /// deletion made while it was out still applies, and one made while the tracks are out has left the rows.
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
        async let trackRead = Self.readTracks(listOnly ? nil : history)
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
        let (index, windows) = await indexReader.read()
        let indexTime = clock.now - started
        let pending = await pendingDeletions()
        let gone = pending.days.union(deletedDuringRead)
        let areaPending = pending.area || areaDeletedDuringRead
        if let index {
            publishRows(index.value, gone: gone, areaPending: areaPending)
            origin = index.origin
            cacheCause = index.origin == .cache ? (index.cacheCause ?? .unreachable) : nil
            fetchedAt = index.fetchedAt
        } else {
            remove(gone)
            if areaPending { days = days.map(Self.updating) }
            if phase != .ready { phase = .failed }
        }
        let (trackSet, tracksTime) = await trackRead
        // Only for the days listed now: a deletion made while the tracks were out has left the rows.
        let shown = Set(days.map(\.date))
        if let trackSet {
            // Also when the index failed: the rows still shown keep their thumbnails.
            tracksFetchedAt = trackSet.fetchedAt
            setTracks(Dictionary(trackSet.value.days.map { ($0.date, $0) }, uniquingKeysWith: { _, last in last })
                .filter { shown.contains($0.key) })
        } else {
            // The thumbnails already known stay, for the days still listed.
            setTracks(tracks.filter { shown.contains($0.key) })
        }
        // The circles may have changed with the history (a deletion confirmed, a zone saved elsewhere).
        if !listOnly { rebuildThumbnails() }
        let source = index.map { $0.origin == .cache ? "saved" : "hub" } ?? "failed"
        log?.record(DiagnosticsEvent(kind: .session, fields: [
            "event": .string("days_load"), "index_ms": .int(Self.milliseconds(indexTime)),
            "tracks_ms": .int(Self.milliseconds(tracksTime)), "rows": .int(days.count), "index_from": .string(source),
            "saved_first": .bool(saved != nil), "windows": .bool(windows), "tracks_ok": .bool(trackSet != nil),
            "list_only": .bool(listOnly)
        ]))
    }

    /// The rows of an index, without the deleted days and with every figure updating while an area deletion is
    /// unconfirmed; the thumbnails already known stay for the days still listed.
    private func publishRows(_ index: [DaySummary], gone: Set<LocalDay>, areaPending: Bool) {
        days = index.filter { !gone.contains($0.date) }.map { areaPending ? Self.updating($0) : $0 }
        let shown = Set(days.map(\.date))
        setTracks(tracks.filter { shown.contains($0.key) })
        phase = .ready
    }

    /// Every route of the history at the coarsest level, only for the thumbnails, with how long the read took;
    /// no read at all without a history (a list-only model).
    nonisolated private static func readTracks(_ history: (any HistoryReading)?) async -> (HistoryValue<TrackSet>?, Duration) {
        guard let history else { return (nil, .zero) }
        let clock = ContinuousClock()
        let started = clock.now
        let value = try? await history.tracks(period: .all, level: MapSimplification.coarsest)
        return (value, clock.now - started)
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        return Int(seconds) * 1000 + Int(attoseconds / 1_000_000_000_000_000)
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
        guard !listOnly else { return }
        thumbnailGeneration += 1
        let generation = thumbnailGeneration
        let previous = thumbnailTask
        thumbnailTask = Task { [weak self] in
            await previous?.value
            await self?.drawThumbnails(generation)
        }
    }

    /// The zone circles and the deleted areas the thumbnails are clipped with.
    private struct Clip: Equatable, Sendable {
        var circles: [ZoneCircle]
        var areas: [PurgedArea]
    }

    private struct Built: Equatable {
        var tracks: [LocalDay: DayTrack]
        var fetchedAt: Date
        var clip: Clip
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
                thumbnails = [:]
                builtFrom = nil
                return
            }
            if clip.circles != clipCircles || clip.areas != clipAreas {
                // A privacy change: no thumbnail clipped by the old circles or areas is shown again.
                clipCircles = clip.circles
                clipAreas = clip.areas
                thumbnails = [:]
            }
            let tracks = tracks
            let fetchedAt = tracksFetchedAt
            let source = Built(tracks: tracks, fetchedAt: fetchedAt, clip: clip)
            if builtFrom == source { return }
            let built = await Task.detached(priority: .utility) {
                ThumbnailFragment.build(tracks, fetchedAt: fetchedAt, clipCircles: clip.circles, purgedAreas: clip.areas)
            }.value
            guard generation == thumbnailGeneration else { return }
            // The circles or areas may have changed while clipping: publish only with the set current now.
            guard await currentClip() == clip, generation == thumbnailGeneration, self.tracks == tracks,
                  tracksFetchedAt == fetchedAt
            else { continue }
            thumbnails = built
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
