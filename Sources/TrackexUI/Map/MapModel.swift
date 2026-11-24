import Foundation
import Observation
import TrackexCore

/// State of the all-time map.
///
/// It loads every day's tracks once per simplification level (`period: .all`) and keeps them in memory, so
/// the period filter and the speed switch only choose what is drawn and never wait on the hub. The level
/// follows the zoom; a level not loaded yet is fetched once while the current one stays on screen. Clip
/// circles are the zones plus the history clip circles; distance bars come from `GET /v1/days`.
@MainActor
@Observable
public final class MapModel {
    public enum Phase: Equatable, Sendable {
        case loading
        case ready
        /// No history could be read and none is cached.
        case failed(String)
    }

    public var filter = MapPeriodFilter() {
        didSet {
            guard filter != oldValue else { return }
            contentRevision += 1
            fitRequest += 1
        }
    }

    public var colourBySpeed = false {
        didSet { if colourBySpeed != oldValue { contentRevision += 1 } }
    }

    /// The day a tap opened; the map pushes the `DayFeature` entry while it is set.
    public var openedDay: LocalDay?

    /// True while the time strip under the period pill is open.
    public var isStripOpen = false

    public private(set) var phase: Phase = .loading
    /// The level the zoom asks for.
    public private(set) var requestedLevel = MapSimplification.coarsest
    /// The level on screen; it trails `requestedLevel` until that level is loaded.
    public private(set) var displayedLevel: Int?
    /// True while the drawn history came from the disk cache because the hub was unreachable.
    public private(set) var isStale = false
    /// Why the saved copy is showing; nil while the hub's answer is. Picks the caption.
    public private(set) var staleCause: HistoryCacheCause?
    /// Where the level on screen came from and when, for the status dot and the Sync sheet. It follows
    /// `displayedLevel`, so a restored saved level brings its own origin and cause back.
    public private(set) var displayedFreshness: HistoryFreshness?
    /// Bumped on every change of what is drawn.
    public private(set) var contentRevision = 0
    /// Bumped whenever the period filter changes, so the map can bring the chosen routes into view.
    public private(set) var fitRequest = 0
    /// When the last read of the tracks was answered by the hub; nil before. A read served from the
    /// saved copy does not count, so the next reload is never held back by the throttle.
    public private(set) var lastFetchedAt: Date?
    /// Each day's distance from the days list; empty until it has been read.
    public private(set) var distances = MapDistances()
    /// True while a level of tracks is being fetched.
    public var isFetching: Bool { !inFlight.isEmpty }
    /// Hub route tiles (v1.1); nil draws every route from the loaded tracks (`MapTiles.swift`).
    public let routeTiles: (any RouteTileProviding)?
    /// What the last reload learnt from `routeTiles`: whether tiles may be drawn, and the points pending upload.
    public private(set) var tileRefresh = RouteTileRefresh.none

    private var loaded: [Int: HistoryValue<TrackSet>] = [:]
    private var inFlight: Set<Int> = []
    private var isReloading = false
    /// An upload landed while a read was running; one more reload follows it.
    private var refreshQueued = false
    /// When a background refresh (upload or import) last ran; uploads within a minute of it are skipped.
    private var lastBackgroundRefreshAt: Date?
    /// Locally deleted days with the sequence of their latest deletion (`HistoryReading.dayDeletions`).
    private var dayDeletions: [LocalDay: Int64] = [:]
    private var zoneCircles: [ZoneCircle] = []
    private var historyCircles: [ZoneCircle] = []

    private let history: any HistoryReading
    private let zones: (any ZoneStoring)?
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void
    /// The one pending refresh for acknowledgements that arrived inside the throttle window.
    private var trailingRefresh: Task<Void, Never>?

    public init(
        history: any HistoryReading, zones: (any ZoneStoring)?, now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        tiles: (any RouteTileProviding)? = nil
    ) {
        routeTiles = tiles
        self.history = history
        self.zones = zones
        self.sleep = sleep
        self.now = now
    }

    // MARK: What is drawn

    /// Every loaded day at the displayed level, oldest first, without a day deleted on this phone after
    /// the level was scrubbed (every drawing, with tiles or without, starts from these). Compared in store
    /// order (`deletionSequence`), so a clock set back cannot let an older read through.
    public var allDays: [DayTrack] {
        guard let displayedLevel, let set = loaded[displayedLevel] else { return [] }
        return withoutLocalDeletions(set.value.days, readAt: set.deletionSequence).sorted { $0.date < $1.date }
    }

    /// `days` without a day this phone deleted after a read at sequence `readAt`.
    func withoutLocalDeletions(_ days: [DayTrack], readAt sequence: Int64) -> [DayTrack] {
        let deletions = dayDeletions
        guard !deletions.isEmpty else { return days }
        return days.filter { day in deletions[day.date].map { $0 <= sequence } ?? true }
    }

    /// The days the period filter selects.
    public var visibleDays: [DayTrack] {
        let filter = filter
        return allDays.filter { filter.contains($0.date) }
    }

    /// Zones and deleted areas, each once.
    public var clipCircles: [ZoneCircle] {
        var seen = Set<ZoneCircle>()
        return (zoneCircles + historyCircles).filter { seen.insert($0).inserted }
    }

    /// The years that hold a loaded day, oldest first.
    public var years: [Int] {
        Array(Set(allDays.map(\.date.year))).sorted()
    }

    /// True when a loaded day lies in `month` of `year`.
    public func hasData(year: Int, month: Int) -> Bool {
        allDays.contains { $0.date.year == year && $0.date.month == month }
    }

    /// True when `day` is a loaded day.
    public func hasData(_ day: LocalDay) -> Bool {
        allDays.contains { $0.date == day }
    }

    public var canStepBack: Bool { filter.stepped(-1, through: allDays.map(\.date)) != nil }
    public var canStepForward: Bool { filter.stepped(1, through: allDays.map(\.date)) != nil }

    // MARK: Inputs

    /// Loads the clip circles and the requested level, unless already loaded.
    public func load() async {
        await loadDayDeletions()
        await checkTileDeletions()
        if historyCircles.isEmpty { await loadHistoryCircles() }
        await fetch(requestedLevel)
        await refreshTiles()
        if distances.isEmpty { await loadDistances() }
        // An upload landed during this load: the reload that was queued for it runs now.
        if refreshQueued, !isReloading { await reload() }
    }

    /// Reads everything again (after returning from a day, where it may have been deleted). The
    /// drawn days stay until the new ones arrive; other levels are fetched again when next needed.
    /// A call while a reload is running does not start a second read: it queues one more reload
    /// after the running one, because that read may have started before the change that asked.
    public func reload() async {
        guard !isReloading else {
            refreshQueued = true
            return
        }
        isReloading = true
        defer { isReloading = false }
        repeat {
            refreshQueued = false
            let level = requestedLevel
            // A deletion made while the map was away leaves the drawing (tiles off, its day out of the
            // loaded tracks) before anything waits on the hub.
            await loadDayDeletions()
            await checkTileDeletions()
            trimForBackground()
            await loadHistoryCircles()
            await fetch(level, force: true)
            await refreshTiles()
            await loadDistances()
        } while refreshQueued
    }

    /// Drops every level but the one on screen (background, memory warning); `zoomChanged` refetches the rest.
    public func trimForBackground() {
        loaded = loaded.filter { $0.key == displayedLevel }
        routeTiles?.trimMemory()
    }

    /// Reads everything again when the last successful read is older than `maxAge` seconds, or while the
    /// map shows the saved copy (so the offline note clears as soon as the hub answers). It does nothing
    /// while a day is open (closing the day reloads), and while the first load or another read is in
    /// flight, except that `maxAge: 0` (for example after an upload) queues one more reload for when
    /// that read ends, so the points it was meant to show are not missed.
    public func reloadIfStale(maxAge: TimeInterval = 60) async {
        guard openedDay == nil else { return }
        if phase == .loading || isReloading || isFetching {
            if maxAge == 0 { refreshQueued = true }
            return
        }
        if !isStale, let last = lastFetchedAt, now().timeIntervalSince(last) < maxAge { return }
        await reload()
    }

    /// An upload or deletion was acknowledged: show its effect, but at most one such refresh a minute, so
    /// a long upload or import does not ask the hub for the history after every batch. Acknowledgements
    /// inside the window are not lost: one trailing refresh runs when the window ends, so the last one
    /// never leaves the map stale.
    public func refreshAfterUpload(minimumInterval: TimeInterval = 60) async {
        if let last = lastBackgroundRefreshAt {
            let elapsed = now().timeIntervalSince(last)
            if elapsed < minimumInterval {
                scheduleTrailingRefresh(after: minimumInterval - elapsed)
                return
            }
        }
        await backgroundRefresh()
    }

    /// An import run finished: read the history once, whatever the minute's throttle says.
    public func refreshAfterImport() async {
        await backgroundRefresh()
    }

    private func backgroundRefresh() async {
        trailingRefresh?.cancel()
        trailingRefresh = nil
        lastBackgroundRefreshAt = now()
        await reloadIfStale(maxAge: 0)
    }

    private func scheduleTrailingRefresh(after delay: TimeInterval) {
        guard trailingRefresh == nil else { return }
        let sleep = sleep
        trailingRefresh = Task { [weak self] in
            do { try await sleep(.seconds(max(delay, 0))) } catch { return }
            await self?.runTrailingRefresh()
        }
    }

    /// The trailing refresh itself: it clears its own handle rather than cancelling it, so its history
    /// read is not cancelled midway.
    private func runTrailingRefresh() async {
        trailingRefresh = nil
        lastBackgroundRefreshAt = now()
        await reloadIfStale(maxAge: 0)
    }

    /// Follows the phone's zones for as long as the caller's task runs.
    public func followZones() async {
        guard let zones else { return }
        for await current in zones.updates() {
            let circles = current.map(\.circle)
            guard circles != zoneCircles else { continue }
            zoneCircles = circles
            contentRevision += 1
            await loadHistoryCircles()
        }
    }

    /// Chooses the level for the map's zoom and fetches it if it is not loaded yet.
    public func zoomChanged(metresPerPoint: Double) async {
        let level = MapSimplification.level(metresPerPoint: metresPerPoint)
        guard level != requestedLevel else { return }
        requestedLevel = level
        if loaded[level] != nil {
            show(level)
        } else {
            await fetch(level)
            // An upload landed during this read: the reload that was queued for it runs now.
            if refreshQueued, !isReloading { await reload() }
        }
    }

    /// Opens the day of the line under a tap, if there is one. While the time strip is open the tap
    /// only closes it.
    @discardableResult
    public func open(at coordinate: Coordinate, toleranceMetres: Double) -> LocalDay? {
        if isStripOpen {
            isStripOpen = false
            return nil
        }
        let day = tappedDay(at: coordinate, toleranceMetres: toleranceMetres)
        if let day { openedDay = day }
        return day
    }

    // MARK: Loading

    private func fetch(_ level: Int, force: Bool = false) async {
        guard force || loaded[level] == nil, !inFlight.contains(level) else { return }
        inFlight.insert(level)
        defer { inFlight.remove(level) }
        do {
            let value = try await history.tracks(period: .all, level: level)
            // A day the hub no longer lists drops the tile cache before the new days are drawn.
            if value.origin == .hub, let routeTiles { await routeTiles.noteHubDays(Set(value.value.days.map(\.date))) }
            let unchanged = loaded[level]?.value == value.value
            loaded[level] = value
            if value.origin == .hub { lastFetchedAt = now() }
            if level == requestedLevel || displayedLevel == nil || displayedLevel == level {
                show(level, redraw: !unchanged)
            }
        } catch {
            if displayedLevel == nil { phase = .failed("History is unavailable. Check the connection to the hub.") }
        }
    }

    /// `redraw: false` keeps `contentRevision` when the same days are already on screen, so the map does
    /// not repaint every tile for a read that changed nothing; the stale flag and the phase still update.
    private func show(_ level: Int, redraw: Bool = true) {
        guard let value = loaded[level] else { return }
        let levelChanged = displayedLevel != level
        displayedLevel = level
        isStale = value.origin == .cache
        staleCause = isStale ? (value.cacheCause ?? .unreachable) : nil
        displayedFreshness = HistoryFreshness(origin: value.origin, fetchedAt: value.fetchedAt, cause: value.cacheCause)
        phase = .ready
        if filter.anchor == nil { filter.anchor = value.value.days.map(\.date).max() }
        if redraw || levelChanged { contentRevision += 1 }
    }

    /// Reads the days list over the loaded days, in windows of at most ten calendar years so each
    /// request stays inside the hub's 3660-day range limit. A failed read keeps the previous totals.
    private func loadDistances() async {
        guard let first = allDays.first?.date, let last = allDays.last?.date else { return }
        var summaries: [DaySummary] = []
        for (start, end) in MapDistances.windows(from: first, to: last) {
            guard let value = try? await history.days(from: start, to: end) else { return }
            summaries += value.value
        }
        distances = MapDistances(summaries)
    }

    /// Asks the tile source whether the deletions still allow tiles (it drops its cache when they
    /// changed); turns tiles off at once when not, so no draw reads a deleted day while the hub is asked.
    private func checkTileDeletions() async {
        guard let routeTiles, tileRefresh.tilesAllowed else { return }
        let allowed = await routeTiles.checkDeletions()
        guard !allowed, tileRefresh.tilesAllowed else { return }
        tileRefresh.tilesAllowed = false
        contentRevision += 1
    }

    /// Asks the tile source whether tiles may be drawn and what is pending upload; redraws on a change.
    private func refreshTiles() async {
        guard let routeTiles else { return }
        let next = await routeTiles.refresh()
        guard next != tileRefresh else { return }
        tileRefresh = next
        contentRevision += 1
    }

    private func loadDayDeletions() async {
        guard let deletions = try? await history.dayDeletions(), deletions != dayDeletions else { return }
        dayDeletions = deletions
        contentRevision += 1
    }

    private func loadHistoryCircles() async {
        guard let circles = try? await history.clipCircles(), circles != historyCircles else { return }
        historyCircles = circles
        contentRevision += 1
    }
}
