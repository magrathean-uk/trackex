import Foundation
import Observation
import TrackexCore

/// State of the all-time map.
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
    /// Bumped when VoiceOver's escape closes the strip (`escapeStrip()`); the bar then focuses the period.
    public internal(set) var periodFocusRequest = 0

    public private(set) var phase: Phase = .loading
    /// The level the zoom asks for.
    public private(set) var requestedLevel = MapSimplification.coarsest
    /// The level on screen; it trails `requestedLevel` until that level is loaded.
    public private(set) var displayedLevel: Int?
    /// True while the drawn history came from the disk cache because the hub was unreachable.
    public private(set) var isStale = false
    /// Why the saved copy is showing; nil while the hub's answer is. Picks the caption.
    public private(set) var staleCause: HistoryCacheCause?
    /// Where the level on screen came from and when, for the map's Status cell and the Status sheet. It follows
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

    private var loaded: [Int: HistoryValue<TrackSet>] = [:]
    private var inFlight: Set<Int> = []
    private var isReloading = false
    /// An upload landed while a read was running; one more reload follows it.
    private var refreshQueued = false
    /// When a background refresh (upload or import) last ran; uploads within a minute of it are skipped.
    private var lastBackgroundRefreshAt: Date?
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
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.history = history
        self.zones = zones
        self.sleep = sleep
        self.now = now
    }

    // MARK: What is drawn

    /// Every loaded day at the displayed level, oldest first.
    public var allDays: [DayTrack] {
        guard let displayedLevel, let set = loaded[displayedLevel] else { return [] }
        return set.value.days.sorted { $0.date < $1.date }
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
        if historyCircles.isEmpty { await loadHistoryCircles() }
        await fetch(requestedLevel)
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
            trimForBackground()
            await loadHistoryCircles()
            await fetch(level, force: true)
            await loadDistances()
        } while refreshQueued
    }

    /// Drops every level but the one on screen (background, memory warning); `zoomChanged` refetches the rest.
    public func trimForBackground() { loaded = loaded.filter { $0.key == displayedLevel } }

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

    public func selectPeriod(_ period: MapPeriod) {
        filter.period = period
        if filter.anchor == nil { filter.anchor = allDays.last?.date }
    }

    /// Time strip: every day.
    public func chooseAllTime() {
        filter.period = .allTime
    }

    /// Time strip: the year, anchored on its latest day with data. A year without data is ignored.
    public func choose(year: Int) {
        guard let anchor = allDays.last(where: { $0.date.year == year })?.date else { return }
        filter = MapPeriodFilter(period: .year, anchor: anchor)
    }

    /// Time strip: a month of the selected year, anchored on its latest day with data. A month
    /// without data, or no year selected, is ignored.
    public func choose(month: Int) {
        guard filter.period != .allTime, let year = filter.anchor?.year,
              let anchor = allDays.last(where: { $0.date.year == year && $0.date.month == month })?.date
        else { return }
        filter = MapPeriodFilter(period: .month, anchor: anchor)
    }

    /// Time strip: one day with data; a day without data is ignored.
    public func choose(day: LocalDay) {
        guard hasData(day) else { return }
        filter = MapPeriodFilter(period: .day, anchor: day)
    }

    /// Moves to the nearest earlier or later period that has data.
    public func step(_ direction: Int) {
        guard let anchor = filter.stepped(direction, through: allDays.map(\.date)) else { return }
        filter.anchor = anchor
    }

    /// Opens the day of the line under a tap, if there is one. While the time strip is open the tap only closes it.
    @discardableResult
    public func open(at coordinate: Coordinate, toleranceMetres: Double) -> LocalDay? {
        if isStripOpen {
            isStripOpen = false
            return nil
        }
        let day = MapHitTest.day(
            at: coordinate, toleranceMetres: toleranceMetres, in: visibleDays, clipCircles: clipCircles)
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

    private func loadHistoryCircles() async {
        guard let circles = try? await history.clipCircles(), circles != historyCircles else { return }
        historyCircles = circles
        contentRevision += 1
    }
}

/// Distance per day from the days list, summed per year and per month for the time strip's bars.
public struct MapDistances: Sendable, Equatable {
    public private(set) var byDay: [LocalDay: Double] = [:]
    public private(set) var byYear: [Int: Double] = [:]
    /// Keyed by `year * 100 + month`.
    private var byMonth: [Int: Double] = [:]

    public init() {}

    public init(_ summaries: [DaySummary]) {
        for summary in summaries {
            let date = summary.date
            byDay[date, default: 0] += summary.distanceMetres
            byYear[date.year, default: 0] += summary.distanceMetres
            byMonth[date.year * 100 + date.month, default: 0] += summary.distanceMetres
        }
    }

    public var isEmpty: Bool { byDay.isEmpty }

    public func year(_ year: Int) -> Double { byYear[year] ?? 0 }

    public func month(_ month: Int, of year: Int) -> Double { byMonth[year * 100 + month] ?? 0 }

    public func day(_ day: LocalDay) -> Double { byDay[day] ?? 0 }

    /// The largest month total of `year`, the scale of its month bars.
    public func longestMonth(of year: Int) -> Double {
        (1...12).map { month($0, of: year) }.max() ?? 0
    }

    /// The largest day of `month` in `year`, the scale of its calendar dots.
    public func longestDay(in month: Int, of year: Int) -> Double {
        byDay.filter { $0.key.year == year && $0.key.month == month }.values.max() ?? 0
    }

    /// Splits `first...last` into windows of at most ten calendar years (at most 3653 days).
    static func windows(from first: LocalDay, to last: LocalDay) -> [(LocalDay, LocalDay)] {
        var result: [(LocalDay, LocalDay)] = []
        var start = first
        while start <= last {
            let decadeEnd = LocalDay(year: start.year + 9, month: 12, day: 31) ?? last
            let end = min(decadeEnd, last)
            result.append((start, end))
            guard let next = LocalDay(year: start.year + 10, month: 1, day: 1) else { break }
            start = next
        }
        return result
    }
}
