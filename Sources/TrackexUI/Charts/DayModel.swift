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
    public private(set) var chart: TTSeriesCanvas.Model?
    public private(set) var clipCircles: [ZoneCircle] = []
    /// True when the figures come from the cache because the hub was unreachable.
    public private(set) var fromCache = false
    /// Why the saved copy shows; nil while the hub's answer does.
    public private(set) var cacheCause: HistoryCacheCause?

    /// The nearest earlier and later days that have history; nil at either end or when the list is unreadable.
    public private(set) var previousDay: LocalDay?
    public private(set) var nextDay: LocalDay?

    /// True once the phone has removed the day, whatever the hub later says.
    public private(set) var dayIsGone = false

    private let history: any HistoryReading
    private let deletions: any DeletionCoordinator

    public init(day: LocalDay, history: any HistoryReading, deletions: any DeletionCoordinator) {
        self.day = day
        self.history = history
        self.deletions = deletions
    }

    public func load() async {
        phase = .loading
        do {
            let value = try await history.day(day)
            let circles = try await history.clipCircles()
            clipCircles = circles
            points = value.value.points
            fromCache = value.origin == .cache
            cacheCause = fromCache ? (value.cacheCause ?? .unreachable) : nil
            // Hidden points stay in `points` and the count, never in the route or the figures.
            let shown = DisplayedPoints.displayed(points)
            var figures = DayStats(points: shown)
            figures.pointCount = points.count
            stats = figures
            lines = DayRoute.lines(of: shown)
            chart = SpeedChartModel.make(points: shown)
            phase = .ready
        } catch {
            phase = .failed("The day could not be read: \(error.localizedDescription)")
        }
    }

    /// Finds the neighbouring days with history for the day pill. The hub answers a days list for at
    /// most 3660 days, so the list is read in windows from 1970 (or the day's own year, if earlier) to
    /// the end of this year (or of the day's own year, if later), so imported old days count too.
    /// A failed read leaves both nil, so the arrows are disabled rather than the screen failing.
    public func loadNeighbours() async {
        let thisYear = Calendar(identifier: .gregorian).component(.year, from: Date())
        guard let start = LocalDay(year: min(1970, day.year), month: 1, day: 1),
              let end = LocalDay(year: max(day.year, thisYear), month: 12, day: 31)
        else { return }
        var withHistory: [LocalDay] = []
        for (from, to) in MapDistances.windows(from: start, to: end) {
            guard let value = try? await history.days(from: from, to: to) else {
                previousDay = nil
                nextDay = nil
                return
            }
            withHistory += value.value.filter { $0.pointCount > 0 }.map(\.date)
        }
        let neighbours = DayNeighbours.around(day, in: withHistory)
        previousDay = neighbours.previous
        nextDay = neighbours.next
    }

    /// Whether the day may be exported: loaded, not being deleted and not deleted. The phone removes
    /// a day before the hub answers, so a file shared after that would outlive the deletion.
    public var canExport: Bool { phase == .ready && !dayIsGone && deletion != .running }

    public func askToDelete() {
        guard deletion == .idle || isFailed else { return }
        deletion = .confirming
    }

    public func cancelDelete() {
        if deletion == .confirming { deletion = .idle }
    }

    /// Runs the deletion once. A second call while one runs or has run does nothing.
    public func confirmDelete() async {
        guard deletion == .confirming else { return }
        deletion = .running
        let ticket: DeletionTicket
        do {
            ticket = try await deletions.delete(.day(day))
        } catch {
            deletion = .failed("The day could not be deleted: \(error.localizedDescription)")
            return
        }
        dayIsGone = true
        deletion = .pending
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

    private var isFailed: Bool {
        if case .failed = deletion { return true }
        return false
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
