import Foundation
import Observation
import TrackexCore

/// State of the day screen: the day's detail, and the delete-this-day flow that runs
/// `DeletionCoordinator` and follows the hub's confirmation.
@MainActor
@Observable
public final class DayModel {
    public enum Phase: Equatable {
        case loading
        case ready
        case failed(String)
    }

    public enum Deletion: Equatable {
        case idle
        /// The one question the screen asks before deleting.
        case confirming
        case running
        /// Removed on the phone; the hub has not confirmed yet ("deletion pending on hub").
        case pending
        case confirmed
        /// Gone from this phone and refused by the hub, which still holds the day: it can be asked for again.
        case refused
        case failed(String)
    }

    public let day: LocalDay
    public private(set) var phase: Phase = .loading
    public private(set) var deletion: Deletion = .idle
    public private(set) var points: [Point] = []
    /// How many of `points` are not shown because a better source covers them.
    public private(set) var hiddenCount = 0
    public private(set) var stats = DayStats(points: [])
    public private(set) var lines: [TrackLine] = []
    /// Where the day's trips start and end, for the Day map (A8, APP-01).
    public private(set) var tripMarks: [DayTripMark] = []
    public private(set) var chart: TrackexSeriesCanvas.Model?
    /// The place of the moment a finger reads on the chart, for the Day map; nil at rest, in a gap and wherever the
    /// map hides the route.
    public private(set) var scrubPlace: DayScrubPlace?
    /// The lines prepared for the Day map once per read of the day or of the rules (#307), never per draw; each
    /// read replaces it, so a superseded preparation is released and never drawn for another day or rules.
    public private(set) var routeIndex = DayRouteIndex.empty
    public private(set) var clipCircles: [ZoneCircle] = []
    /// Deleted areas: applied to `points` and passed to export, each only to what was recorded before it (#75).
    public private(set) var purgedAreas: [PurgedArea] = []
    /// The store's rules revision `clipCircles` and `purgedAreas` were read at; nil without a store.
    public private(set) var rulesRevision: Int64?
    /// The newest rules revision the store has announced or a read returned, set the moment a notification arrives
    /// (before any reread), also while the day loads (round 3 medium 4). The export closes an open share on it.
    public private(set) var latestRulesRevision: Int64?
    /// True when the figures come from the cache because the hub was unreachable.
    public private(set) var fromCache = false
    /// Why the saved copy shows; nil while the hub's answer does.
    public private(set) var cacheCause: HistoryCacheCause?
    /// True when nothing was saved for the day and the hub could not be asked: only the phone's points show.
    public private(set) var partial = false
    /// True when the latest refresh failed and the figures are what an earlier read gave (#303); cleared by the
    /// next successful read. The screen shows it beside the data, so a retained day never reads as fresh.
    public private(set) var refreshFailed = false

    /// The nearest earlier and later days that have history; nil at either end or when the list is unreadable.
    public internal(set) var previousDay: LocalDay?
    public internal(set) var nextDay: LocalDay?
    /// True while no reading of the days list has answered since a hold or a failure took the neighbours away.
    @ObservationIgnored var neighboursMissing = false
    @ObservationIgnored var today: @MainActor () -> LocalDay = { DaysSummary.today() }  // Tests set another date.

    /// True once the phone has removed the day, whatever the hub later says.
    public private(set) var dayIsGone = false
    /// True while the hub's answer to the latest deletion of a day gone from this phone is a refusal.
    private(set) var refusedByHub = false
    /// The locale whose units the chart uses; the Day view sets it from the shell's locale, which follows
    /// the Distance units picker. A change rebuilds the chart from the shown points.
    public var unitsLocale: Locale = .autoupdatingCurrent {
        didSet {
            guard unitsLocale != oldValue, chart != nil else { return }
            showChart(of: DisplayedPoints.displayed(points))
        }
    }

    /// The day's points as read, before any deleted area was applied: what tells a real trip end from one a
    /// purge made (APP-01).
    @ObservationIgnored private var recorded: [Point] = []
    /// The samples the chart reads at a scrub position, made with it and replaced with it.
    @ObservationIgnored private(set) var chartReadings: SpeedChartModel.Readings?
    let history: any HistoryReading
    private let deletions: any DeletionCoordinator
    private let diagnostics: (any DiagnosticsLog)?
    /// Bumped by every read of the day; a read publishes only while it is still the latest, so an earlier reply
    /// never replaces a later one. UInt64, never Int (arm64_32 watch).
    @ObservationIgnored private var readGeneration: UInt64 = 0
    @ObservationIgnored private var routeGeneration: UInt64 = 0

    public init(
        day: LocalDay, history: any HistoryReading, deletions: any DeletionCoordinator,
        diagnostics: (any DiagnosticsLog)? = nil
    ) {
        self.day = day
        self.history = history
        self.deletions = deletions
        self.diagnostics = diagnostics
    }

    public func load() async {
        await loadDay()
        await recoverNeighbours()
    }

    private func loadDay() async {
        phase = .loading
        refreshFailed = false
        await read(refreshing: false)
    }

    /// The day's points under `rules`. Hidden points stay in `points` and the count, never in the route or the figures.
    private func show(_ dayPoints: [Point], under rules: ClipRules) {
        clipCircles = rules.circles
        purgedAreas = rules.purgedAreas
        rulesRevision = rules.revision
        points = PurgedArea.scrub(dayPoints, areas: rules.purgedAreas)
        let shown = DisplayedPoints.displayed(points)
        hiddenCount = points.count - shown.count
        var figures = DayStats(points: shown)
        figures.pointCount = points.count
        stats = figures
        lines = DayRoute.lines(of: shown, areas: rules.purgedAreas)
        routeGeneration &+= 1
        routeIndex = DayRouteIndex(
            revision: .init(day: day, rules: rules.revision, generation: routeGeneration), lines: lines)
        tripMarks = DayTripMark.marks(of: shown, recorded: recorded, areas: rules.purgedAreas)
        showChart(of: shown)
        scrubPlace = nil
    }

    /// Replaces the chart and its samples together, so the old samples are released. A units change keeps `scrubPlace`:
    /// the finger is still on the same moment.
    private func showChart(of shown: [Point]) {
        let prepared = SpeedChartModel.prepare(points: shown, locale: unitsLocale)
        chart = prepared?.chart
        chartReadings = prepared?.readings
    }

    /// Follows the finger on the speed chart, in hours since the day's first point; nil when it lifts.
    public func scrub(to hours: Double?) {
        let point = hours.flatMap { chartReadings?.point(at: $0) }
        let place = point.flatMap { DayScrubPlace($0, zones: clipCircles, areas: purgedAreas) }
        if place != scrubPlace { scrubPlace = place }
    }

    /// Follows zone and deletion changes while the screen is open (round 2 review): the route is hidden at once
    /// and drawn again under the new rules, so it is never drawn through a zone saved meanwhile. Returns when the
    /// task is cancelled or the reader's changes end.
    public func followRules() async {
        for await revision in history.clipRuleChanges() {
            note(revision)
            guard phase == .ready, !dayIsGone, revision != rulesRevision else { continue }
            // Withdraw all results, including export, until the rules have caught up.
            await loadDay()
        }
    }

    private struct RulesNotSettled: Error {}

    private func settledRules() async throws -> ClipRules {
        for _ in 0..<4 {
            try Task.checkCancellation()
            let rules = try await history.clipRules()
            note(history.rulesRevisionNow())
            if let latest = latestRulesRevision {
                guard let revision = rules.revision, revision >= latest else { continue }
            }
            return rules
        }
        throw RulesNotSettled()
    }

    private func note(_ revision: Int64?) {
        guard let revision else { return }
        latestRulesRevision = max(latestRulesRevision ?? revision, revision)
    }

    private func showPending(_ ticket: DeletionTicket) {
        record("day_delete_already_pending")
        dayIsGone = true
        deletion = .pending
        phase = .ready
        Task { await follow(ticket) }
    }

    /// The hub refused the day's deletion when it was asked for earlier, and nothing has replaced it since.
    private func hubRefusedThisDay() async -> Bool {
        guard deletion == .idle, let refused = try? await deletions.refusedDays() else { return false }
        return refused.contains { $0.target == .day(day) }
    }

    private func showRefused() {
        record("day_delete_already_refused")
        dayIsGone = true
        refusedByHub = true
        deletion = .refused
        phase = .ready
    }

    /// Shows a day with nothing left on this phone as what its deletion is; false when no deletion stands for it.
    private func showDeletion(pending: DeletionTicket?, refused: Bool) -> Bool {
        if let pending { showPending(pending) } else if refused { showRefused() } else { return false }
        return true
    }

    /// The zones, deleted areas and rules revision as they stand now, read together, for an export (#211).
    public nonisolated func currentClipRules() async throws -> ClipRules {
        try await history.clipRules()
    }

    /// The store's rules revision read now, synchronously (`HistoryReading.rulesRevisionNow`).
    public func rulesRevisionNow() -> Int64? { history.rulesRevisionNow() }

    /// Whether the day may be exported: loaded, not being deleted and not deleted. The phone removes
    /// a day before the hub answers, so a file shared after that would outlive the deletion.
    public var canExport: Bool { phase == .ready && !dayIsGone && deletion != .running }

    /// Whether the screen offers Delete: not while a deletion runs, is pending or is done, not for a day
    /// already gone from this phone, and not for a loaded day with no points (a deleted day's scrubbed
    /// cache). A day that could not be read (offline, never cached) can still be deleted: the store
    /// deletes by day without its detail. So can a day whose deletion the hub refused: a new confirmation makes a
    /// new deletion.
    public var canDelete: Bool { refusal == nil }

    /// Why Delete is not offered now, for the log; nil when it is.
    private var refusal: String? {
        switch deletion {
        case .running, .pending, .confirmed: return stateName
        case .idle, .confirming, .refused, .failed: break
        }
        if refusedByHub { return nil }
        if dayIsGone { return "gone" }
        switch phase {
        case .loading: return "loading"
        case .ready where points.isEmpty: return "empty"
        case .ready, .failed: return nil
        }
    }

    /// Opens the one question. Logs either way; while a deletion runs or after it there is nothing to ask.
    public func askToDelete() {
        if let refusal {
            record("day_delete_ignored", ["step": "ask", "state": refusal])
            return
        }
        deletion = .confirming
        record("day_delete_asked")
    }

    public func cancelDelete() {
        record("day_delete_cancelled", ["state": stateName])
        if deletion == .confirming { deletion = refusedByHub ? .refused : .idle }
    }

    /// The question's Delete button. The tap is the owner's confirmation, so the day is deleted whatever
    /// the screen's question state became meanwhile (a lost `.confirming` used to make this a silent
    /// no-op); only a deletion already running or done is not started again, and that is logged and
    /// already on screen. The state turns `.running` before this returns, so the question cannot come
    /// back while the deletion starts. The returned task runs the deletion and follows the hub.
    @discardableResult
    public func confirmDelete() -> Task<Void, Never>? {
        if let refusal {
            record("day_delete_ignored", ["step": "confirm", "state": refusal])
            return nil
        }
        record("day_delete_confirmed", ["state": stateName])
        deletion = .running
        return Task { await runDelete() }
    }

    private func runDelete() async {
        let ticket: DeletionTicket
        do {
            ticket = try await deletions.delete(.day(day))
        } catch {
            let error = error as NSError
            record("day_delete_failed", ["error_domain": error.domain, "error_code": String(error.code)])
            deletion = .failed("The day could not be deleted: \(error.localizedDescription)")
            return
        }
        record("day_delete_done", ["local_deleted": String(ticket.localDeleted)])
        dayIsGone = true
        refusedByHub = false
        deletion = .pending
        // A day deleted without its detail (it could not be read) now shows as deleted.
        if case .failed = phase { phase = .ready }
        await follow(ticket)
    }

    /// Follows a queued day delete until the hub confirms or refuses it.
    private func follow(_ ticket: DeletionTicket) async {
        for await state in deletions.updates(for: ticket.id) {
            switch state {
            case .pending:
                deletion = .pending
            case .confirmed:
                await history.invalidate(after: .day(day))
                deletion = .confirmed
            case .quarantined:
                refusedByHub = true
                deletion = .refused
            }
        }
    }

    /// One `transfer` line per step of the delete-this-day flow; never the day or a coordinate.
    private func record(_ event: String, _ extra: [String: String] = [:]) {
        var fields: [String: DiagnosticsValue] = ["event": .string(event), "target": .string("day")]
        for (key, value) in extra { fields[key] = .string(value) }
        diagnostics?.record(DiagnosticsEvent(kind: .transfer, fields: fields))
    }
}

// MARK: Reading

extension DayModel {
    /// Reads the open day again without hiding what it shows (#177): back in the foreground, or after a history
    /// change, the figures and the points a new export takes include what was recorded meanwhile. A day being
    /// deleted or gone from this phone stays as it is.
    public func refresh() async {
        guard phase != .loading, !dayIsGone, deletion != .running else { return }
        await read(refreshing: true)
        await recoverNeighbours()
    }

    private func read(refreshing: Bool) async {
        readGeneration &+= 1
        let generation = readGeneration
        // After each await: a newer read, or for a refresh a deletion started meanwhile, owns the screen.
        func current() -> Bool { generation == readGeneration && (!refreshing || (!dayIsGone && deletion != .running)) }
        // A day already deleted on this phone and waiting for the hub (opened again from the map, the
        // period pill or a day arrow) shows as pending and offers no second delete, unless points were
        // recorded on it since: the read still runs (tombstones hide the deleted points, local points
        // recorded later stay), and those show and can be deleted (R1-ALERTS round 4).
        let pendingTicket = deletion == .idle
            ? try? await deletions.pending().first(where: { $0.target == .day(day) }) : nil
        do {
            let value = try await history.day(day)
            guard current() else { return }
            if value.value.points.isEmpty {
                let refused = await hubRefusedThisDay()
                guard current() else { return }
                if showDeletion(pending: pendingTicket, refused: refused) { return }
            }
            // Read after the day, so a purge made while it was read still applies to its points. A newer revision
            // announced while this ran is read before anything is shown (round 3 medium 4).
            let rules: ClipRules
            do {
                rules = try await settledRules()
            } catch {
                guard current(), !Task.isCancelled else { return }
                phase = .failed("The day’s privacy rules could not be verified. Try again.")
                return
            }
            guard current(), !Task.isCancelled else { return }
            note(rules.revision)
            fromCache = value.origin == .cache
            cacheCause = fromCache ? (value.cacheCause ?? .unreachable) : nil
            if cacheCause == .recoveryHeld { dropNeighbours() }
            partial = value.partial
            refreshFailed = false
            recorded = value.value.points
            show(value.value.points, under: rules)
            phase = .ready
        } catch {
            let refused = await hubRefusedThisDay()
            guard current() else { return }
            readFailed(error, refreshing: refreshing, pendingTicket: pendingTicket, refused: refused)
        }
    }

    private func readFailed(_ error: any Error, refreshing: Bool, pendingTicket: DeletionTicket?, refused: Bool) {
        if let held = HistoryHeld(error) {
            recorded = []
            show([], under: ClipRules(circles: clipCircles, purgedAreas: purgedAreas, revision: rulesRevision))
            cacheCause = .recoveryHeld
            fromCache = false
            partial = false
            refreshFailed = false
            dropNeighbours()
            phase = .failed(held.detail)
        } else if let pendingTicket {
            showPending(pendingTicket)
        } else if refused, !refreshing || phase != .ready {
            showRefused()
        } else if !refreshing || phase != .ready {
            phase = .failed("The day could not be read: \(error.localizedDescription)")
        } else {
            // The shown day stays, marked as not current.
            refreshFailed = true
        }
    }
}
