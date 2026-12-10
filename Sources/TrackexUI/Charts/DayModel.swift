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
        case failed(String)
    }

    public let day: LocalDay
    public private(set) var phase: Phase = .loading
    public private(set) var deletion: Deletion = .idle
    public private(set) var points: [Point] = []
    public private(set) var stats = DayStats(points: [])
    public private(set) var lines: [TrackLine] = []
    /// Where the day's trips start and end, for the Day map (A8, APP-01).
    public private(set) var tripMarks: [DayTripMark] = []
    public private(set) var chart: TrackexSeriesCanvas.Model?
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

    /// The nearest earlier and later days that have history; nil at either end or when the list is unreadable.
    public private(set) var previousDay: LocalDay?
    public private(set) var nextDay: LocalDay?

    /// True once the phone has removed the day, whatever the hub later says.
    public private(set) var dayIsGone = false
    /// The locale whose units the chart uses; the Day view sets it from the shell's locale, which follows
    /// the Distance units picker. A change rebuilds the chart from the shown points.
    public var unitsLocale: Locale = .autoupdatingCurrent {
        didSet {
            guard unitsLocale != oldValue, chart != nil else { return }
            chart = SpeedChartModel.make(points: DisplayedPoints.displayed(points), locale: unitsLocale)
        }
    }

    /// The day's points as read, before any deleted area was applied: what tells a real trip end from one a
    /// purge made (APP-01).
    @ObservationIgnored private var recorded: [Point] = []
    private let history: any HistoryReading
    private let deletions: any DeletionCoordinator
    private let diagnostics: (any DiagnosticsLog)?
    /// Bumped by every read of the day; a read publishes only while it is still the latest, so an earlier reply
    /// never replaces a later one. UInt64, never Int (arm64_32 watch).
    @ObservationIgnored private var readGeneration: UInt64 = 0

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
        phase = .loading
        await read(refreshing: false)
    }

    /// The day's points under `rules`. Hidden points stay in `points` and the count, never in the route or the figures.
    private func show(_ dayPoints: [Point], under rules: ClipRules) {
        clipCircles = rules.circles
        purgedAreas = rules.purgedAreas
        rulesRevision = rules.revision
        points = PurgedArea.scrub(dayPoints, areas: rules.purgedAreas)
        let shown = DisplayedPoints.displayed(points)
        var figures = DayStats(points: shown)
        figures.pointCount = points.count
        stats = figures
        lines = DayRoute.lines(of: shown)
        tripMarks = DayTripMark.marks(of: shown, recorded: recorded, areas: rules.purgedAreas)
        chart = SpeedChartModel.make(points: shown, locale: unitsLocale)
    }

    /// Follows zone and deletion changes while the screen is open (round 2 review): the route is hidden at once
    /// and drawn again under the new rules, so it is never drawn through a zone saved meanwhile. Returns when the
    /// task is cancelled or the reader's changes end.
    public func followRules() async {
        for await revision in history.clipRuleChanges() {
            note(revision)
            guard phase == .ready, revision != rulesRevision else { continue }
            lines = []
            guard let rules = try? await history.clipRules() else { continue }
            // A load that finished meanwhile may already show newer rules.
            if let shown = rulesRevision, let read = rules.revision, read < shown { continue }
            show(points, under: rules)
        }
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

    /// Finds the neighbouring recorded days from the same whole-range query used by Days.
    /// Show saved neighbours first, including on older hubs that use bounded windows.
    public func loadNeighbours() async {
        let thisYear = Calendar(identifier: .gregorian).component(.year, from: Date())
        guard let first = LocalDay("0001-01-01"), let last = LocalDay("9999-12-31"),
              let start = LocalDay(year: min(1970, day.year), month: 1, day: 1),
              let end = LocalDay(year: max(day.year, thisYear), month: 12, day: 31)
        else { return }
        // The fixed decades Days saves an older hub's index under (#178), so the saved neighbours are found offline
        // after a new year; a day before 1970 needs the earlier windows as well.
        let windows = day.year >= 1970 ? DayRangeWindows.olderHubDecades(through: max(day.year, thisYear))
            : DayRangeWindows.windows(from: start, to: end)
        let saved: [DaySummary]?
        let calendar = Calendar.current
        let now = calendar.dateComponents([.year, .month, .day], from: Date())
        if let whole = await history.savedDays(from: first, to: last) {
            saved = whole.value
        } else if day.year >= 1970, let year = now.year, let month = now.month, let date = now.day,
                  let today = LocalDay(year: year, month: month, day: date) {
            // The same lookup as Days, including the shorter windows build 17 saved (#178).
            saved = await DayRangeWindows.savedOlderHubIndex(
                today: today, through: max(day.year, thisYear), history: history)?.flatMap(\.value)
        } else {
            saved = await neighbourIndex(in: windows) { await history.savedDays(from: $0, to: $1) }
        }
        guard !Task.isCancelled else { return }
        if let saved { setNeighbours(saved) }

        if let whole = try? await history.days(from: first, to: last) {
            setNeighbours(whole.value)
            return
        }
        guard !Task.isCancelled else { return }
        let index = await neighbourIndex(in: windows) { try? await history.days(from: $0, to: $1) }
        guard !Task.isCancelled else { return }
        setNeighbours(index ?? saved ?? [])
    }

    private func neighbourIndex(
        in windows: [(LocalDay, LocalDay)],
        read: (LocalDay, LocalDay) async -> HistoryValue<[DaySummary]>?
    ) async -> [DaySummary]? {
        var index: [DaySummary] = []
        for (from, to) in windows {
            guard let value = await read(from, to) else { return nil }
            index += value.value
        }
        return index
    }

    private func setNeighbours(_ index: [DaySummary]) {
        guard cacheCause != .recoveryHeld else { return }
        let withHistory = index.filter { $0.pointCount > 0 }.map(\.date)
        let neighbours = DayNeighbours.around(day, in: withHistory)
        previousDay = neighbours.previous
        nextDay = neighbours.next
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
    /// deletes by day without its detail.
    public var canDelete: Bool { refusal == nil }

    /// Why Delete is not offered now, for the log; nil when it is.
    private var refusal: String? {
        switch deletion {
        case .running, .pending, .confirmed: return stateName
        case .idle, .confirming, .failed: break
        }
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
        if deletion == .confirming { deletion = .idle }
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
                deletion = .failed(
                    "The hub refused to delete this day, so it is still on the hub. "
                        + "The refused request is counted in Upload details in Status.")
            }
        }
    }

    /// One `transfer` line per step of the delete-this-day flow; never the day or a coordinate.
    private func record(_ event: String, _ extra: [String: String] = [:]) {
        var fields: [String: DiagnosticsValue] = ["event": .string(event), "target": .string("day")]
        for (key, value) in extra { fields[key] = .string(value) }
        diagnostics?.record(DiagnosticsEvent(kind: .transfer, fields: fields))
    }

    private var stateName: String {
        switch deletion {
        case .idle: "idle"
        case .confirming: "confirming"
        case .running: "running"
        case .pending: "pending"
        case .confirmed: "confirmed"
        case .failed: "failed"
        }
    }

    /// Text for the deletion banner, nil when no deletion has started.
    public var deletionBanner: String? {
        switch deletion {
        case .pending: "Deletion pending on hub"
        case .confirmed: "Deleted on the hub"
        case let .failed(message): message
        case .idle, .confirming, .running: nil
        }
    }
}

/// The days either side of one day, among the days that have history.
public enum DayNeighbours {
    public static func around(_ day: LocalDay, in days: [LocalDay]) -> (previous: LocalDay?, next: LocalDay?) {
        (days.filter { $0 < day }.max(), days.filter { $0 > day }.min())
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
            if let pendingTicket, value.value.points.isEmpty {
                showPending(pendingTicket)
                return
            }
            // Read after the day, so a purge made while it was read still applies to its points. A newer revision
            // announced while this ran is read before anything is shown (round 3 medium 4).
            var rules = try await history.clipRules()
            for _ in 0..<3 {
                guard let latest = latestRulesRevision, let read = rules.revision, read < latest else { break }
                rules = try await history.clipRules()
            }
            guard current() else { return }
            note(rules.revision)
            fromCache = value.origin == .cache
            cacheCause = fromCache ? (value.cacheCause ?? .unreachable) : nil
            if cacheCause == .recoveryHeld { (previousDay, nextDay) = (nil, nil) }
            partial = value.partial
            recorded = value.value.points
            show(value.value.points, under: rules)
            phase = .ready
        } catch {
            guard current() else { return }
            readFailed(error, refreshing: refreshing, pendingTicket: pendingTicket)
        }
    }

    private func readFailed(_ error: any Error, refreshing: Bool, pendingTicket: DeletionTicket?) {
        if let failure = error as? HubError, failure.holdsRecoveredHistory {
            recorded = []
            show([], under: ClipRules(circles: clipCircles, purgedAreas: purgedAreas, revision: rulesRevision))
            cacheCause = .recoveryHeld
            fromCache = false
            partial = false
            (previousDay, nextDay) = (nil, nil)
            phase = .failed("Trackex could not verify the hub’s recovery.")
        } else if let pendingTicket {
            showPending(pendingTicket)
        } else if !refreshing || phase != .ready {
            phase = .failed("The day could not be read: \(error.localizedDescription)")
        }
    }
}

/// A8: one start or end mark of a trip on the Day map, with the circles it must keep clear of besides the zones.
public struct DayTripMark: Sendable, Hashable {
    public enum Kind: Sendable, Hashable { case start, end }
    public var kind: Kind
    public var coordinate: Coordinate
    public var keepClear: [ZoneCircle]

    public init(kind: Kind, coordinate: Coordinate, keepClear: [ZoneCircle] = []) {
        self.kind = kind
        self.coordinate = coordinate
        self.keepClear = keepClear
    }

    /// The marks of the route segments of `shown` (the points drawn, as `DayRoute.lines` cuts them): a start at a
    /// segment's first point and an end at its last, only where recording really started or ended. An end made by
    /// a deleted area (the next recorded point of its source purged, or the edge to it crossing the area) has no
    /// mark, and each mark keeps clear of every deleted area that applies to its point (recorded before it).
    static func marks(of shown: [Point], recorded: [Point], areas: [PurgedArea]) -> [DayTripMark] {
        struct Key: Hashable {
            var source: PointSource
            var time: Int64
            init(_ point: Point) { (source, time) = (point.source, point.timestamp.epochMilliseconds) }
        }
        var cutBefore = Set<Key>(), cutAfter = Set<Key>()
        if !areas.isEmpty {
            for run in Dictionary(grouping: recorded, by: \.source).values {
                let sorted = run.sorted { $0.timestamp < $1.timestamp }
                for (a, b) in zip(sorted, sorted.dropFirst()) where areas.contains(where: { area in
                    area.covers(a) || area.covers(b) || (b.timestamp < area.deletedAt
                        && CircleClip.crosses(from: a.coordinate, to: b.coordinate, circle: area.circle))
                }) {
                    cutAfter.insert(Key(a))
                    cutBefore.insert(Key(b))
                }
            }
        }
        func mark(_ kind: Kind, _ point: Point) -> DayTripMark {
            DayTripMark(
                kind: kind, coordinate: point.coordinate,
                keepClear: areas.filter { point.timestamp < $0.deletedAt }.map(\.circle))
        }
        var marks: [DayTripMark] = []
        for segment in DayRoute.segments(of: shown) where segment.count >= 2 {
            guard let first = segment.first, let last = segment.last else { continue }
            if !cutBefore.contains(Key(first)) { marks.append(mark(.start, first)) }
            if !cutAfter.contains(Key(last)) { marks.append(mark(.end, last)) }
        }
        return marks
    }
}
