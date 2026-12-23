import Foundation
import TrackexCore
@testable import TrackexUI

actor ChartsHistory: HistoryReading {
    var points: [Point]
    var failing = false
    private var recoveryHeld = false
    var failClip = false
    var failDays = false
    private var wholeIndexOnly = false
    var dayList: [DaySummary] = []
    private(set) var dayRequests: [(from: LocalDay, to: LocalDay)] = []
    var origin: HistoryOrigin = .hub
    var partial = false
    var cause: HistoryCacheCause?
    private(set) var invalidated: [DeletionTarget] = []

    private var purged: [PurgedArea] = []
    /// Reported by `purgedAreas()` from the next detail read on: a purge landing while the detail is out.
    private var purgeDuringRead: [PurgedArea]?
    private var holdNext = false
    private var held: CheckedContinuation<Void, Never>?
    private var heldWaiter: CheckedContinuation<Void, Never>?

    init(points: [Point]) { self.points = points }
    func setPoints(_ value: [Point]) { points = value }
    func purgeWhileReadingDay(_ areas: [PurgedArea]) { purgeDuringRead = areas }
    /// Parks the next detail read after it took its snapshot of the points, until `releaseDay()`.
    func holdNextDay() { holdNext = true }
    func waitUntilDayHeld() async {
        if held != nil { return }
        await withCheckedContinuation { heldWaiter = $0 }
    }
    func releaseDay() { held?.resume(); held = nil }
    func purgedAreas() async throws -> [PurgedArea] { purged }
    func setFailing(_ value: Bool) { failing = value }
    func setOrigin(_ origin: HistoryOrigin, cause: HistoryCacheCause?, partial: Bool) {
        self.origin = origin
        self.cause = cause
        self.partial = partial
    }
    func setRecoveryHeld(_ value: Bool = true) { recoveryHeld = value }
    func setFailClip(_ value: Bool) { failClip = value }
    func setFailDays(_ value: Bool) { failDays = value }
    /// The ranges with a saved copy of the index, by exact key (as the history cache keeps them).
    private var savedRanges: [(LocalDay, LocalDay)] = []
    func setSavedRanges(_ value: [(LocalDay, LocalDay)]) { savedRanges = value }
    func savedDays(from start: LocalDay, to end: LocalDay) async -> HistoryValue<[DaySummary]>? {
        guard savedRanges.contains(where: { $0 == start && $1 == end }) else { return nil }
        return HistoryValue(value: dayList.filter { $0.date >= start && $0.date <= end }, origin: .cache, fetchedAt: Date())
    }
    func serveOnlyTheWholeIndex() { wholeIndexOnly = true }
    func setDayList(_ value: [DaySummary]) { dayList = value }
    func setOrigin(_ value: HistoryOrigin) { origin = value }
    func setCause(_ value: HistoryCacheCause?) { cause = value }

    /// Like the hub: a range over 3660 days is refused (400 invalid_query).
    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> {
        dayRequests.append((start, end))
        let wholeIndex = start == LocalDay("0001-01-01") && end == LocalDay("9999-12-31")
        let daysInRange = ChartsFixture.dayNumber(end) - ChartsFixture.dayNumber(start) + 1
        if failDays || (wholeIndexOnly ? !wholeIndex : daysInRange > 3660) {
            throw ChartsStubError()
        }
        let inRange = dayList.filter { $0.date >= start && $0.date <= end }
        return HistoryValue(value: inRange, origin: origin, fetchedAt: Date())
    }
    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> {
        if recoveryHeld { throw HubError.server(status: 503, code: "history_unavailable") }
        if failing { throw ChartsStubError() }
        let snapshot = points
        if let areas = purgeDuringRead {
            purgeDuringRead = nil
            purged = areas
        }
        if holdNext {
            holdNext = false
            await withCheckedContinuation { continuation in
                held = continuation
                heldWaiter?.resume()
                heldWaiter = nil
            }
        }
        return HistoryValue(
            value: DayDetail(date: date, points: snapshot), origin: origin, fetchedAt: Date(), cacheCause: cause, partial: partial)
    }
    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> { throw ChartsStubError() }
    func clipCircles() async throws -> [ZoneCircle] {
        if failClip { throw ChartsStubError() }
        return [ZoneCircle(centre: Coordinate(latitude: 51, longitude: 0), radiusMetres: 50)]
    }
    func invalidate(after target: DeletionTarget) async { invalidated.append(target) }
}

actor ChartsDeletions: DeletionCoordinator {
    var script: [DeletionState]
    var failDelete = false
    var holdDelete = false
    private var held: CheckedContinuation<Void, Never>?
    private var entered: CheckedContinuation<Void, Never>?
    private(set) var targets: [DeletionTarget] = []

    init(script: [DeletionState]) { self.script = script }
    func setScript(_ value: [DeletionState]) { script = value }
    func setFailDelete(_ value: Bool) { failDelete = value }
    func setHoldDelete(_ value: Bool) { holdDelete = value }
    func release() { held?.resume(); held = nil }

    /// Returns once `delete` is parked on its hold, so a release can never run before the hold exists.
    func waitUntilHeld() async {
        if held != nil { return }
        await withCheckedContinuation { entered = $0 }
    }

    func delete(_ target: DeletionTarget) async throws -> DeletionTicket {
        if failDelete { throw ChartsStubError() }
        if holdDelete {
            await withCheckedContinuation { continuation in
                held = continuation
                entered?.resume()
                entered = nil
            }
        }
        targets.append(target)
        return DeletionTicket(id: DeletionID(rawValue: 1), target: target, localDeleted: 11)
    }
    func state(of id: DeletionID) async throws -> DeletionState { script.last ?? .pending(localDeleted: 11) }
    nonisolated func updates(for id: DeletionID) -> AsyncStream<DeletionState> {
        AsyncStream { continuation in
            Task {
                for state in await self.script { continuation.yield(state) }
                continuation.finish()
            }
        }
    }
    var pendingTickets: [DeletionTicket] = []
    func setPending(_ tickets: [DeletionTicket]) { pendingTickets = tickets }
    func pending() async throws -> [DeletionTicket] { pendingTickets }
    private var refusedTickets: [DeletionTicket] = []
    func setRefused(_ tickets: [DeletionTicket]) { refusedTickets = tickets }
    func refusedDays() async throws -> [DeletionTicket] { refusedTickets }
}
