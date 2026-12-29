import Foundation
import TrackexCore
@testable import Trackex

/// A scripted history: the index by window, the tracks and the clip circles, each able to fail; the next
/// index read or tracks read can be held until released.
final class FakeDaysHistory: HistoryReading, @unchecked Sendable {
    struct Failed: Error {}
    private let lock = NSLock()
    private var state = State()
    private struct State {
        var index: [DaySummary] = []
        var saved: [DaySummary]?
        /// When set, only these exact ranges have a saved copy (the cache's keys).
        var savedRanges: [(LocalDay, LocalDay)]?
        var tracks: [DayTrack] = []
        var daysFail = false
        /// What a failed index read throws; nil throws `Failed`.
        var daysError: HubError?
        var recoveryHeld = false
        var tracksFail = false
        var tracksIncomplete = false
        var circlesFail = false
        var circles: [ZoneCircle] = []
        var purged: [PurgedArea] = []
        var windows: [(LocalDay, LocalDay)] = []
        var trackPeriods: [TrackPeriod] = []
        var refuseLongRanges = false
        var holdIndex = false
        var holdIndexAfterRead = false
        var hold = false
        var parked = false
        var held: CheckedContinuation<Void, Never>?
    }

    var index: [DaySummary] { get { lock.withLock { state.index } } set { lock.withLock { state.index = newValue } } }
    var saved: [DaySummary]? { get { lock.withLock { state.saved } } set { lock.withLock { state.saved = newValue } } }
    var savedRanges: [(LocalDay, LocalDay)]? {
        get { lock.withLock { state.savedRanges } } set { lock.withLock { state.savedRanges = newValue } }
    }
    var tracks: [DayTrack] { get { lock.withLock { state.tracks } } set { lock.withLock { state.tracks = newValue } } }
    var daysFail: Bool { get { lock.withLock { state.daysFail } } set { lock.withLock { state.daysFail = newValue } } }
    /// Fails every index read with this error; nil lets them succeed again.
    var daysError: HubError? {
        get { lock.withLock { state.daysError } }
        set { lock.withLock { (state.daysError, state.daysFail) = (newValue, newValue != nil) } }
    }
    var recoveryHeld: Bool { get { lock.withLock { state.recoveryHeld } } set { lock.withLock { state.recoveryHeld = newValue } } }
    var tracksFail: Bool { get { lock.withLock { state.tracksFail } } set { lock.withLock { state.tracksFail = newValue } } }
    /// Answers a tracks read as the hub does while it is still building some of the days.
    var tracksIncomplete: Bool {
        get { lock.withLock { state.tracksIncomplete } } set { lock.withLock { state.tracksIncomplete = newValue } }
    }
    var circlesFail: Bool { get { lock.withLock { state.circlesFail } } set { lock.withLock { state.circlesFail = newValue } } }
    var refuseLongRanges: Bool {
        get { lock.withLock { state.refuseLongRanges } } set { lock.withLock { state.refuseLongRanges = newValue } }
    }
    var purged: [PurgedArea] { get { lock.withLock { state.purged } } set { lock.withLock { state.purged = newValue } } }
    var windows: [(LocalDay, LocalDay)] { lock.withLock { state.windows } }
    /// The period of every tracks read, in order.
    var trackPeriods: [TrackPeriod] { lock.withLock { state.trackPeriods } }
    func clearTrackPeriods() { lock.withLock { state.trackPeriods = [] } }
    var parked: Bool { lock.withLock { state.parked } }

    /// Parks the next tracks read (a load whose index is already read).
    func holdNextLoad() { lock.withLock { state.hold = true } }
    /// Parks the next index read.
    func holdNextIndex() { lock.withLock { state.holdIndex = true } }
    /// Parks the next index read after it took its reply, so a change made meanwhile is not in it.
    func holdNextIndexAfterRead() { lock.withLock { state.holdIndexAfterRead = true } }
    func release() {
        let held = lock.withLock {
            defer {
                state.held = nil
                state.parked = false
            }
            return state.held
        }
        held?.resume()
    }

    private func park() async {
        await withCheckedContinuation { continuation in
            lock.withLock {
                state.held = continuation
                state.parked = true
            }
        }
    }

    /// The civil days from `start` to `end`, both counted, in the proleptic Gregorian calendar as the hub counts
    /// them (Foundation's Gregorian calendar turns Julian before 1582).
    private static func inclusiveDays(from start: LocalDay, to end: LocalDay) -> Int {
        func number(_ date: LocalDay) -> Int {
            // Years counted from March, so that a leap day is the last day of its year.
            let year = date.month > 2 ? date.year : date.year - 1
            let dayOfYear = (153 * ((date.month + 9) % 12) + 2) / 5 + date.day - 1
            return year * 365 + year / 4 - year / 100 + year / 400 + dayOfYear
        }
        return number(end) - number(start) + 1
    }

    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> {
        let (hold, refuse) = lock.withLock {
            state.windows.append((start, end))
            defer { state.holdIndex = false }
            return (state.holdIndex, state.refuseLongRanges && Self.inclusiveDays(from: start, to: end) > 3660)
        }
        if hold { await park() }
        if refuse { throw HubError.rejected(status: 400, code: "invalid_query", message: "at most 3660 days") }
        let (fail, index, holdAfter) = lock.withLock {
            defer { state.holdIndexAfterRead = false }
            return (state.daysFail, state.index, state.holdIndexAfterRead)
        }
        if holdAfter { await park() }
        if recoveryHeld { throw HubError.server(status: 503, code: "history_unavailable") }
        if fail {
            if let daysError { throw daysError }
            throw Failed()
        }
        return HistoryValue(value: index.filter { start <= $0.date && $0.date <= end }, origin: .hub, fetchedAt: Date())
    }

    func savedDays(from start: LocalDay, to end: LocalDay) async -> HistoryValue<[DaySummary]>? {
        guard let saved = lock.withLock({ state.saved }) else { return nil }
        if let ranges = lock.withLock({ state.savedRanges }), !ranges.contains(where: { $0 == start && $1 == end }) { return nil }
        return HistoryValue(value: saved.filter { start <= $0.date && $0.date <= end }, origin: .cache, fetchedAt: Date())
    }

    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> { throw Failed() }

    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> {
        let hold = lock.withLock {
            state.trackPeriods.append(period)
            defer { state.hold = false }
            return state.hold
        }
        if hold { await park() }
        let (fail, tracks) = lock.withLock { (state.tracksFail, state.tracks) }
        if fail { throw Failed() }
        // As the hub: a year's read holds that year's days only, a day's read that day.
        let inPeriod = tracks.filter { track in
            switch period {
            case let .year(year): track.date.year == year
            case let .month(year, month): track.date.year == year && track.date.month == month
            case let .day(day): track.date == day
            case .all: true
            }
        }
        return HistoryValue(
            value: TrackSet(period: period, level: level, days: inPeriod), origin: .hub, fetchedAt: Date(),
            incomplete: tracksIncomplete)
    }

    func clipCircles() async throws -> [ZoneCircle] {
        let (fail, circles) = lock.withLock { (state.circlesFail, state.circles) }
        if fail { throw Failed() }
        return circles
    }

    func purgedAreas() async throws -> [PurgedArea] {
        let (fail, purged) = lock.withLock { (state.circlesFail, state.purged) }
        if fail { throw Failed() }
        return purged
    }

    func invalidate(after target: DeletionTarget) async {}
}

final class FakeDeletions: DeletionCoordinator, @unchecked Sendable {
    private let lock = NSLock()
    private var targets: [DeletionTarget] = []
    var pendingTargets: [DeletionTarget] {
        get { lock.withLock { targets } }
        set { lock.withLock { targets = newValue } }
    }

    func delete(_ target: DeletionTarget) async throws -> DeletionTicket { throw HubError.notPaired }
    func state(of id: DeletionID) async throws -> DeletionState { throw HubError.notPaired }
    func updates(for id: DeletionID) -> AsyncStream<DeletionState> { AsyncStream { $0.finish() } }
    func pending() async throws -> [DeletionTicket] {
        pendingTargets.enumerated().map { DeletionTicket(id: DeletionID(rawValue: Int64($0.offset)), target: $0.element, localDeleted: 0) }
    }
}

/// Zones whose updates the test drives.
final class StreamZones: ZoneStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Zone] = []
    private let stream: AsyncStream<[Zone]>
    private let continuation: AsyncStream<[Zone]>.Continuation

    init() { (stream, continuation) = AsyncStream<[Zone]>.makeStream() }

    func set(_ zones: [Zone]) {
        lock.withLock { stored = zones }
        continuation.yield(zones)
    }
    func finish() { continuation.finish() }

    func zones() async throws -> [Zone] { lock.withLock { stored } }
    func save(_ zone: Zone) async throws {}
    func remove(id: UUID) async throws {}
    func updates() -> AsyncStream<[Zone]> { stream }
}
