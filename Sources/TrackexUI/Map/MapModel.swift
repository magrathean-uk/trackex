import Foundation
import Observation
import TrackexCore

/// State for the all-time map. It fetches track levels on demand as zoom changes and uses hub tiles for large
/// histories when their summary is verified. Zones and local area purges clip the geometry in either mode.
@MainActor
@Observable
public final class MapModel {
    public enum Phase: Equatable, Sendable {
        case loading
        case ready
        /// No history could be read and none is cached.
        case failed(String)
    }

    /// The day a tap opened; the map pushes the `DayFeature` entry while it is set.
    public var openedDay: LocalDay?

    public internal(set) var phase: Phase = .loading
    /// The level the zoom asks for.
    public private(set) var requestedLevel = MapSimplification.coarsest
    /// The level on screen; it trails `requestedLevel` until that level is loaded.
    public internal(set) var displayedLevel: Int?
    /// True while the drawn history came from the disk cache because the hub was unreachable.
    public internal(set) var isStale = false
    /// Why the saved copy is showing; nil while the hub's answer is. Picks the caption.
    public internal(set) var staleCause: HistoryCacheCause?
    /// Where the level on screen came from and when, for the map's Status cell and the Status sheet. It follows
    /// `displayedLevel`, so a restored saved level brings its own origin and cause back.
    public internal(set) var displayedFreshness: HistoryFreshness?
    /// Bumped on every change of what is drawn.
    public internal(set) var contentRevision = 0
    /// A2: no route in view (`MapRoutesReturn`); a raised `framingRequest` frames the history (`showMyRoutes`).
    public var routesOutOfView = false
    public internal(set) var framingRequest = 0
    /// Bumped with `contentRevision` on every change that can alter what the hub tiles or the whole history
    /// show (deletions, zones, deleted areas, the tile answer, a recovery boundary, a new whole-history read),
    /// but not for a change of the pending points or of today's read alone: the map then repaints only the
    /// areas those touched (M2). Read with `contentRevision`, which carries the observation.
    @ObservationIgnored public internal(set) var drawGeneration = 0
    /// When the last read of the tracks was answered by the hub; nil before. A read served from the
    /// saved copy does not count, so the next reload is never held back by the throttle.
    public internal(set) var lastFetchedAt: Date?
    /// True while a level of tracks is being fetched.
    public var isFetching: Bool { !inFlight.isEmpty }
    /// Hub route tiles (v1.1); nil draws every route from the loaded tracks (`MapTiles.swift`).
    public let routeTiles: (any RouteTileProviding)?
    /// What the last reload learnt from `routeTiles`: whether tiles may be drawn, and the points pending upload.
    public internal(set) var tileRefresh = RouteTileRefresh.none

    var loaded: [Int: HistoryValue<TrackSet>] = [:]
    /// Each loaded level's days as drawn: oldest first, deleted areas cut out (`redraw`).
    var drawn: [Int: [DayTrack]] = [:]
    /// The tap index of each level's `drawn` days, built with them off the main actor (`accept`); nil after a
    /// redraw on the main actor, when a tap scans the days instead.
    @ObservationIgnored var hitIndex: [Int: MapHitIndex] = [:]
    /// Whether the coarsest level's whole-history days (`MapTileMode.isLarge`) are large enough for tiles.
    /// Decided from the coarsest level whenever it is read or redrawn, so one history gives one answer at every
    /// zoom; it survives a trim that drops the coarsest level. Not observed: `contentRevision` carries every
    /// change. The tile summary overrides it (`historyIsLarge`).
    @ObservationIgnored var coarsestIsLarge = false
    /// Deletion checks that refused tiles; a tile refresh that waited across one does not turn them back on.
    @ObservationIgnored private var tilesRefused = 0
    @ObservationIgnored var recoveryEpoch = 0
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
    var purgedAreas: [PurgedArea] = []

    private let history: any HistoryReading
    private let zones: (any ZoneStoring)?
    let now: @Sendable () -> Date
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
        return withoutLocalDeletions(drawn[displayedLevel] ?? [], readAt: set.deletionSequence)
    }

    /// The displayed level's days recorded on `day`, deleted days left out, without copying the rest of the
    /// history (what tile mode strokes itself: today).
    func displayedDays(on day: LocalDay?) -> [DayTrack] {
        guard let day, let displayedLevel, let set = loaded[displayedLevel] else { return [] }
        let matching = (drawn[displayedLevel] ?? []).filter { $0.date == day }
        return withoutLocalDeletions(matching, readAt: set.deletionSequence)
    }

    /// `days` without a day this phone deleted after a read at sequence `readAt`.
    func withoutLocalDeletions(_ days: [DayTrack], readAt sequence: Int64) -> [DayTrack] {
        let deletions = dayDeletions
        guard !deletions.isEmpty else { return days }
        return days.filter { day in deletions[day.date].map { $0 <= sequence } ?? true }
    }

    /// Zones, each once.
    public var clipCircles: [ZoneCircle] {
        var seen = Set<ZoneCircle>()
        return (zoneCircles + historyCircles).filter { seen.insert($0).inserted }
    }

    // MARK: Inputs

    /// Loads the clip circles and the requested level, unless already loaded.
    public func load() async {
        // Registered here, not in `init`: the store keeps one observer slot, and SwiftUI builds a throwaway model
        // on every re-render of the host view. Only the model that loads is the live one.
        routeTiles?.observeRecoveryHolds { [weak self] reason in
            Task { @MainActor [weak self] in self?.holdRecoveredHistory(reason, clearTiles: false) }
        }
        await loadDayDeletions()
        await checkTileDeletions()
        if historyCircles.isEmpty { await loadHistoryCircles() }
        // The tile source first: its summary decides whether tiles draw, and so what to read.
        await refreshTiles()
        var tried: Slot?
        if tileRefresh.summary == nil {
            // No summary: the coarsest level decides whether tiles draw, and so whether a finer one is needed.
            await fetch(MapSimplification.coarsest, period: .all)
            tried = Slot(level: MapSimplification.coarsest, period: .all)
        }
        await showWantedLevel(skipping: tried)
        // An upload landed during this load: the reload that was queued for it runs now.
        if refreshQueued, !isReloading { await reload() }
    }

    /// Reads everything again (after returning from a day, where it may have been deleted). The
    /// drawn days stay until the new ones arrive; other levels are fetched again when next needed.
    /// A call while a reload is running does not start a second read: it queues one more reload
    /// after the running one, because that read may have started before the change that asked.
    public func reload() async {
        guard !isReloading else { return await queueReload() }
        isReloading = true
        defer { isReloading = false }
        repeat {
            refreshQueued = false
            // A deletion made while the map was away leaves the drawing (tiles off, its day out of the
            // loaded tracks) before anything waits on the hub.
            await loadDayDeletions()
            await checkTileDeletions()
            trimForBackground()
            await loadHistoryCircles()
            // Read once the deletions and the tile summary are settled, so tiles on or off decides what is
            // read: today's tracks or the coarsest level in tile mode, otherwise the zoom's level. Anything else
            // the answer asks for after the read (tiles turning off) is read by `showWantedLevel`.
            await refreshTiles()
            let fetched = wantedSlot
            await fetch(fetched.level, period: fetched.period, force: true)
            await showWantedLevel(skipping: fetched)
        } while refreshQueued
    }

    /// One more reload after the running read; a deletion asking for it leaves the drawing now (#170).
    private func queueReload() async {
        refreshQueued = true
        await loadDayDeletions()
        await checkTileDeletions()
    }

    /// Drops every level but the one on screen (background, memory warning); `zoomChanged` refetches the rest.
    /// In tile mode with the summary the one on screen holds today alone.
    public func trimForBackground() {
        loaded = loaded.filter { $0.key == displayedLevel }
        drawn = drawn.filter { $0.key == displayedLevel }
        hitIndex = hitIndex.filter { $0.key == displayedLevel }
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
            if maxAge == 0 { await queueReload() }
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
            drawGeneration += 1
            contentRevision += 1
            await loadHistoryCircles()
        }
    }

    /// Chooses the level for the map's zoom and fetches it if it is not loaded yet, unless the routes are
    /// drawn from tiles, which show the detail themselves (`wantedLevel`).
    public func zoomChanged(metresPerPoint: Double) async {
        let level = MapSimplification.level(metresPerPoint: metresPerPoint)
        guard level != requestedLevel else { return }
        requestedLevel = level
        await showWantedLevel()
        // An upload landed during this read: the reload that was queued for it runs now.
        if refreshQueued, !isReloading { await reload() }
    }

    /// Shows the wanted level and period, fetching it first when it is not loaded yet. It also covers the
    /// tiles turning off while zoomed in (the requested level is fetched then) and on again (the coarsest
    /// level, or today alone, is shown again). `skipping` leaves out a fetch of what the caller has just tried.
    private func showWantedLevel(skipping tried: Slot? = nil) async {
        let slot = wantedSlot
        if holds(slot) {
            if displayedLevel != slot.level { show(slot.level) }
        } else if slot != tried {
            await fetch(slot.level, period: slot.period)
        }
    }
}

// MARK: Loading

extension MapModel {

    private func fetch(_ level: Int, period: TrackPeriod = .all, force: Bool = false) async {
        guard tileRefresh.recovery.hold == nil else { return }
        guard force || !holds(Slot(level: level, period: period)), !inFlight.contains(level) else { return }
        inFlight.insert(level)
        defer { inFlight.remove(level) }
        let requestedRecoveryEpoch = recoveryEpoch
        do {
            let value = try await history.tracks(period: period, level: level)
            guard requestedRecoveryEpoch == recoveryEpoch else { return }
            if value.origin == .cache, tileRefresh.recovery.position != nil {
                holdRecoveredHistory(.cannotVerify)
                return
            }
            await noteHubDaysIfNeeded(value, period: period)
            guard requestedRecoveryEpoch == recoveryEpoch else { return }
            await accept(value, at: level)
        } catch {
            guard requestedRecoveryEpoch == recoveryEpoch else { return }
            handleFetchFailure(error, period: period)
        }
    }

    /// `redraw: false` keeps `contentRevision` when the same days are already on screen, so the map does
    /// not repaint every tile for a read that changed nothing; the stale flag and the phase still update.
    func show(_ level: Int, redraw: Bool = true) {
        guard let value = loaded[level] else { return }
        let levelChanged = displayedLevel != level
        displayedLevel = level
        isStale = value.origin == .cache
        staleCause = isStale ? (value.cacheCause ?? .unreachable) : nil
        displayedFreshness = HistoryFreshness(origin: value.origin, fetchedAt: value.fetchedAt, cause: value.cacheCause)
        phase = .ready
        if redraw || levelChanged { contentRevision += 1 }
    }

    /// Reads the clip circles and the deleted areas; a new deleted area redraws every loaded level.
    private func loadHistoryCircles() async {
        let circles = try? await history.clipCircles()
        let areas = try? await history.purgedAreas()
        var changed = false
        if let circles, circles != historyCircles {
            historyCircles = circles
            changed = true
        }
        if let areas, areas != purgedAreas {
            let learnt = areas.filter { !purgedAreas.contains($0) }
            purgedAreas = areas
            for level in loaded.keys { redraw(level) }
            // The pending layer was read before these areas were known (APP-06): cut them out now, not at the
            // next tile refresh, which may still be waiting on the hub.
            tileRefresh.pending = Self.clipPending(tileRefresh.pending, to: learnt)
            changed = true
        }
        if changed {
            drawGeneration += 1
            contentRevision += 1
        }
    }

    /// Asks the tile source whether the deletions still allow tiles (it drops its cache when they
    /// changed); turns tiles off at once when not, so no draw reads a deleted day while the hub is asked.
    private func checkTileDeletions() async {
        guard let routeTiles, tileRefresh.tilesAllowed else { return }
        let allowed = await routeTiles.checkDeletions()
        guard !allowed else { return }
        tilesRefused += 1
        guard tileRefresh.tilesAllowed else { return }
        tileRefresh.tilesAllowed = false
        drawGeneration += 1
        contentRevision += 1
    }

    /// Asks the tile source whether tiles may be drawn and what is pending upload; redraws on a change. A
    /// deletion check that refused tiles while the source was asked wins over its answer, which may have been
    /// decided before that deletion: tiles stay off until the reload queued for it.
    private func refreshTiles() async {
        guard let routeTiles else { return }
        let refused = tilesRefused
        let previousRecovery = tileRefresh.recovery
        let areasBefore = purgedAreas
        var next = await routeTiles.refresh()
        if tilesRefused != refused { next.tilesAllowed = false }
        // An area learnt while the source was asked may postdate its pending read (APP-06).
        next.pending = Self.clipPending(next.pending, to: purgedAreas.filter { !areasBefore.contains($0) })
        guard next != tileRefresh else { return }
        var samePending = next
        samePending.pending = tileRefresh.pending
        if samePending != tileRefresh { drawGeneration += 1 }
        tileRefresh = next
        if recoveryBoundaryChanged(from: previousRecovery, to: next.recovery) {
            clearHistoryGeometry()
            if let reason = next.recovery.hold {
                phase = .failed(reason.mapCaption)
            } else {
                phase = .loading
            }
        } else {
            contentRevision += 1
            if let reason = next.recovery.hold { phase = .failed(reason.mapCaption) }
        }
    }

    /// Pending tracks with `areas` cut out whatever their time (lines carry none, and pending points never
    /// reached the hub, so a confirmation does not cover them); `pending` itself when `areas` is empty.
    static func clipPending(_ pending: [DayTrack], to areas: [PurgedArea]) -> [DayTrack] {
        guard !areas.isEmpty else { return pending }
        return PurgedArea.clip(pending, fetchedAt: .distantPast, areas: areas)
    }

    /// Merged per day at the higher sequence (tombstones are permanent): a read answering late cannot restore a day.
    private func loadDayDeletions() async {
        guard let read = try? await history.dayDeletions(), case let merged = dayDeletions.merging(read, uniquingKeysWith: max),
              merged != dayDeletions else { return }
        dayDeletions = merged
        updateHistoryIsLarge()
        drawGeneration += 1
        contentRevision += 1
    }
}
