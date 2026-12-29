import Foundation
import Observation
import TrackexCore

/// State for the all-time map. It fetches track levels on demand as zoom changes and uses hub tiles for large
/// histories when their summary is verified. Zones and local area purges clip the geometry in either mode.
@MainActor
@Observable
public final class MapModel {
    /// Whether the exclusion rules (zones and deleted areas) are confirmed. Until they are, no route is drawn, tapped
    /// or framed: the base map stays usable and `unavailable` shows one retry notice (the Day map's `settledRules`).
    public enum RulesState: Equatable, Sendable {
        /// Not read yet, or a change was announced and the answer is awaited.
        case unread
        case confirmed
        /// The last read failed or the observation ended.
        case unavailable
    }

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
    /// Today's read failed under the tile hold with nothing saved on screen (APP-08); cleared by the next level shown.
    public internal(set) var loadFailed = false
    /// Where the level on screen came from and when, for the map's Status cell and the Status sheet. It follows
    /// `displayedLevel`, so a restored saved level brings its own origin and cause back.
    public internal(set) var displayedFreshness: HistoryFreshness?
    /// When the hub last gave a complete answer for the history on screen. A failed or partial attempt leaves it
    /// as it was, so the time Settings shows is never a time the map was not confirmed (#292).
    public internal(set) var lastConfirmedAt: Date?
    /// A refresh failed while geometry from an earlier read stays on screen; cleared by the next hub answer.
    public internal(set) var refreshFailedOverContent = false
    /// A tile is still missing after loading, as the tile layer reports it (`noteTileCoverage`).
    public internal(set) var tilesMissing = false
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
    /// Bumped with `contentRevision` when the hub tiles alone are to be drawn again, which asks for those not in
    /// memory (`repaintTiles`); the lines the phone strokes stay.
    @ObservationIgnored var tileRepaints = 0
    /// The tile memory was emptied (background, memory warning) and the overlay not drawn again since.
    @ObservationIgnored private var tilesTrimmed = false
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
    @ObservationIgnored var tilesRefused = 0
    @ObservationIgnored var recoveryEpoch = 0
    /// The track reads running. Keyed by recovery epoch and slot, so a read from before a recovery boundary, whose
    /// answer is dropped, does not stop the read that replaces it.
    var inFlight: Set<PendingRead> = []
    private var isReloading = false
    /// An upload landed while a read was running; one more reload follows it.
    private var refreshQueued = false
    /// When a background refresh (upload or import) last ran; uploads within a minute of it are skipped.
    private var lastBackgroundRefreshAt: Date?
    /// Locally deleted days with the sequence of their latest deletion (`HistoryReading.dayDeletions`).
    var dayDeletions: [LocalDay: Int64] = [:]
    private var zoneCircles: [ZoneCircle] = []
    var historyCircles: [ZoneCircle] = []
    var purgedAreas: [PurgedArea] = []
    /// Whether the zones and deleted areas that clip every route are known (`RulesState`).
    public internal(set) var rules = RulesState.unread
    /// The rules revision `historyCircles` and `purgedAreas` were read at; nil without a store.
    @ObservationIgnored var confirmedRulesRevision: Int64?
    /// The newest rules revision announced or returned by a read (as `DayModel.latestRulesRevision`).
    @ObservationIgnored var latestRulesRevision: Int64?
    /// Each rules read takes the next number; only the newest read's answer is applied.
    @ObservationIgnored var rulesReadToken = 0
    /// Zone emissions fully applied, for the tests.
    @ObservationIgnored var zoneUpdatesApplied = 0
    @ObservationIgnored var rulesRetry: Task<Void, Never>?
    @ObservationIgnored var rulesRetries = 0
    static let rulesRetryLimit = 5
    /// How long `followZones` waits before it observes again after the stream ended or a read failed.
    static let rulesRetryDelay: Duration = .seconds(5)

    let history: any HistoryReading
    private let zones: (any ZoneStoring)?
    let now: @Sendable () -> Date
    let sleep: @Sendable (Duration) async throws -> Void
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
        guard rulesConfirmed, let displayedLevel, let set = loaded[displayedLevel] else { return [] }
        return withoutLocalDeletions(drawn[displayedLevel] ?? [], readAt: set.deletionSequence)
    }

    /// The displayed level's days recorded on `day`, deleted days left out, without copying the rest of the
    /// history (what tile mode strokes itself: today).
    func displayedDays(on day: LocalDay?) -> [DayTrack] {
        guard rulesConfirmed, let day, let displayedLevel, let set = loaded[displayedLevel] else { return [] }
        let matching = (drawn[displayedLevel] ?? []).filter { $0.date == day }
        return withoutLocalDeletions(matching, readAt: set.deletionSequence)
    }

    /// `days` without a day this phone deleted after a read at sequence `readAt`.
    func withoutLocalDeletions(_ days: [DayTrack], readAt sequence: Int64) -> [DayTrack] {
        let deletions = dayDeletions
        guard !deletions.isEmpty else { return days }
        return days.filter { day in deletions[day.date].map { $0 <= sequence } ?? true }
    }

    public var rulesConfirmed: Bool { rules == .confirmed }

    /// Zones, each once. Only meaningful while `rulesConfirmed`: nothing is drawn or tapped before.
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
        if !rulesConfirmed { await loadHistoryCircles() }
        // The tile source first: its summary decides whether tiles draw, and so what to read.
        await refreshTiles()
        // The saved tiles are drawn from here on: today's tracks, which an unreachable hub can keep waiting for a whole
        // request timeout, do not hold the map at loading.
        if phase == .loading, drawsFromTiles, tileRefresh.hasCache { phase = .ready }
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
            dropUnusedLevels()
            await loadHistoryCircles()
            // Read once the deletions and the tile summary are settled, so tiles on or off decides what is
            // read: today's tracks or the coarsest level in tile mode, otherwise the zoom's level. Anything else
            // the answer asks for after the read (tiles turning off) is read by `showWantedLevel`.
            await refreshTiles()
            // The refresh made the tiles that failed due again: a draw of their areas asks for them.
            if tilesMissing { repaintTiles() }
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

    /// Background or a memory warning: drops every level but the one on screen and the tiles in memory
    /// (`restoreTrimmedTiles` brings those in view back).
    public func trimForBackground() {
        dropUnusedLevels()
        routeTiles?.trimMemory()
        tilesTrimmed = true
    }

    /// The map is active after a trim: the tile overlay is drawn again, so the tiles in view return to memory,
    /// where a tap looks for them.
    public func restoreTrimmedTiles() {
        guard tilesTrimmed else { return }
        tilesTrimmed = false
        if drawsFromTiles { repaintTiles() }
    }

    private func repaintTiles() {
        tileRepaints += 1
        contentRevision += 1
    }

    /// Drops every level but the one on screen; `zoomChanged` refetches the rest. In tile mode with the summary the
    /// one on screen holds today alone.
    private func dropUnusedLevels() {
        loaded = loaded.filter { $0.key == displayedLevel }
        drawn = drawn.filter { $0.key == displayedLevel }
        hitIndex = hitIndex.filter { $0.key == displayedLevel }
    }

    /// Reads everything again when the last successful read is older than `maxAge` seconds, or while the
    /// map shows the saved copy (so the offline note clears as soon as the hub answers) or holds routes back (the
    /// hub may have confirmed the deletion while the app was away). It does nothing
    /// while a day is open (closing the day reloads), and while the first load or another read is in
    /// flight, except that `maxAge: 0` (for example after an upload) queues one more reload for when
    /// that read ends, so the points it was meant to show are not missed.
    public func reloadIfStale(maxAge: TimeInterval = 60) async {
        guard openedDay == nil else { return }
        if phase == .loading || isReloading || isFetching {
            if maxAge == 0 { await queueReload() }
            return
        }
        if rulesConfirmed, !isStale, !routesHeldForTiles, let last = lastFetchedAt, now().timeIntervalSince(last) < maxAge { return }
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

    /// An import run finished, or the hub confirmed a deletion: read the history once, whatever the minute's throttle says.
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
    /// The stream ending or a failed rules read leaves the rules unknown (nothing is drawn); it then observes
    /// again after a pause, without another edit being needed.
    public func followZones() async {
        guard let zones else { return }
        var seenZones = false
        while !Task.isCancelled {
            for await current in zones.updates() {
                let circles = current.map(\.circle)
                guard circles != zoneCircles else { continue }
                // A zone changed (or the first list is not in the rules already read): what is drawn follows rules
                // that are no longer known to be the latest, so it is withheld until they are read again.
                if seenZones || !Set(circles).isSubset(of: Set(historyCircles)) { supersedeRules() }
                seenZones = true
                zoneCircles = circles
                drawGeneration += 1
                contentRevision += 1
                await loadHistoryCircles()
                zoneUpdatesApplied += 1
            }
            guard !Task.isCancelled else { return }
            // The stream finished (the store's observation failed): the rules may be changing unseen.
            holdRules(.unavailable)
            do { try await sleep(Self.rulesRetryDelay) } catch { return }
            await loadHistoryCircles()
        }
    }

    /// Chooses the level for the map's zoom and fetches it if it is not loaded yet: of the whole history, or of
    /// today alone while tiles draw the rest (`wantedLevel`).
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
