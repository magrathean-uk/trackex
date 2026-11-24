import Foundation
import Testing
import TrackexCore
import TrackexUI
@testable import Trackex

/// B13-TABS fix round: the Days index, local deletions, change following and clip safety.
@MainActor
@Suite struct DaysModelTests {
    private let d1 = LocalDay(year: 2026, month: 11, day: 23)!
    private let d2 = LocalDay(year: 2026, month: 11, day: 24)!
    private let d3 = LocalDay(year: 2026, month: 11, day: 25)!, today = LocalDay(year: 2026, month: 11, day: 25)!
    private let old = LocalDay(year: 2011, month: 5, day: 2)!

    private func summary(_ date: LocalDay, speed: Double = 2) -> DaySummary {
        DaySummary(date: date, distanceMetres: 1000, durationSeconds: 600, maxSpeed: speed, pointCount: 10)
    }

    /// A route from (10, 20) one kilometre north.
    private func track(_ date: LocalDay) -> DayTrack {
        DayTrack(date: date, lines: [
            TrackLine(
                coordinates: [Coordinate(latitude: 10, longitude: 20), Coordinate(latitude: 10.009, longitude: 20)],
                source: .phone, meanSpeed: 2, visits: 1)
        ])
    }

    private func model(_ history: FakeDaysHistory, zones: (any ZoneStoring)? = nil, deletions: (any DeletionCoordinator)? = nil)
        -> DaysModel {
        DaysModel(history: history, zones: zones, deletions: deletions, isOffline: { false }, today: { today })
    }

    /// Waits for `condition` for up to two seconds of wall time.
    private func until(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(condition(), "timed out waiting for \(what)")
    }

    // MARK: 1. The index comes from /days

    @Test func everyDayWithPointsIsListedEvenWithoutADrawableTrack() async {
        let history = FakeDaysHistory()
        history.index = [summary(d2), summary(d1), summary(old)]
        history.tracks = [track(d1)]  // d2 has one point, no track feature; `old` lies outside the drawable range
        let days = model(history)
        await days.load()
        #expect(days.phase == .ready)
        #expect(Set(days.days.map(\.date)) == [d1, d2, old])
        #expect(days.summary(today: today).fastest != nil)
    }

    @Test func aFailedTrackReadLeavesTheIndexWithRowsWithoutThumbnails() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1), summary(d2)]
        history.tracksFail = true
        let days = model(history)
        await days.load()
        await days.thumbnailsSettled()
        #expect(days.phase == .ready)
        #expect(days.days.map(\.date) == [d1, d2])
        #expect(days.thumbnails.isEmpty)
    }

    /// Round 2, ruling 4: no fixed decade windows. A day in 2030 or 1989 is listed, from one read whose
    /// saved copy does not change with the date.
    @Test func aDayInAnyYearIsListedFromOneWholeIndexRead() async {
        let history = FakeDaysHistory()
        let future = LocalDay(year: 2030, month: 1, day: 1)!, past = LocalDay(year: 1989, month: 12, day: 31)!
        history.index = [summary(past), summary(d1), summary(future)]
        let days = model(history)
        await days.load()
        #expect(Set(days.days.map(\.date)) == [past, d1, future])
        #expect(history.windows.count == 1, "one read, one saved copy")
        let first = history.windows.first
        await days.load()
        #expect(history.windows.last?.0 == first?.0 && history.windows.last?.1 == first?.1)
    }

    /// A hub from before whole-index reads refuses more than 3660 days: the index is read in windows.
    @Test func aHubRefusingTheWholeRangeIsReadInWindows() async {
        let history = FakeDaysHistory()
        history.index = [summary(old), summary(d1)]
        history.refuseLongRanges = true
        let days = model(history)
        await days.load()
        #expect(days.phase == .ready)
        #expect(days.days.map(\.date) == [old, d1])
    }

    // MARK: 2. A local deletion leaves at once

    @Test func aLocalDeletionLeavesAtOnceAndACacheMissKeepsItGone() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1), summary(d2, speed: 40)]
        history.tracks = [track(d1), track(d2)]
        let days = model(history)
        await days.load()
        #expect(days.summary(today: today).fastest?.date == d2)
        // Offline, and the saved copy's key does not match: every read fails.
        history.daysFail = true
        history.tracksFail = true
        await days.historyChanged(deletion: .day(d2))
        #expect(days.days.map(\.date) == [d1])
        #expect(days.tracks[d2] == nil)
        #expect(days.summary(today: today).fastest?.date == d1)
        await days.load()  // pull to refresh repeats the miss
        #expect(days.phase == .ready)
        #expect(days.days.map(\.date) == [d1])
    }

    @Test func aPendingDeletionHidesTheDayOnACacheMissWithoutAnEvent() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1), summary(d2)]
        let deletions = FakeDeletions()
        let days = model(history, deletions: deletions)
        await days.load()
        #expect(days.days.count == 2)
        deletions.pendingTargets = [.day(d2)]
        history.daysFail = true
        await days.load()
        #expect(days.days.map(\.date) == [d1])
    }

    // MARK: 3. Changes while mounted

    @Test func aRefreshAskedDuringALoadRunsAfterIt() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1)]
        history.holdNextLoad()
        let days = model(history)
        let first = Task { await days.load() }
        await until("the first read to park") { history.parked }
        history.index = [summary(d1), summary(d3)]
        await days.historyChanged(deletion: nil)  // returns at once: queued behind the running read
        history.release()
        await first.value
        #expect(days.days.map(\.date) == [d1, d3])
    }

    @Test func aNewZoneClipsTheThumbnailsAtOnce() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1)]
        history.tracks = [track(d1)]
        let zones = StreamZones()
        let days = model(history, zones: zones)
        await days.load()
        await days.thumbnailsSettled()
        let before = days.thumbnails[d1]?.flatMap(\.points) ?? []
        #expect(before.count == 2)
        let follow = Task { await days.followZones() }
        let circle = ZoneCircle(centre: Coordinate(latitude: 10.0045, longitude: 20), radiusMetres: 200)
        zones.set([Zone(id: UUID(), name: "Home", circle: circle)])
        await until("the zone to reach the clip circles") { days.clipCircles?.contains(circle) == true }
        await days.thumbnailsSettled()
        let after = days.thumbnails[d1] ?? []
        #expect(after.count == 2, "the route is cut in two at the zone")
        let set = ZoneSet(circles: [circle])
        #expect(after.flatMap(\.points).allSatisfy { (set.distanceToEdge($0) ?? 0) > -0.01 })
        follow.cancel()
        zones.finish()
    }

    // MARK: 4. Clip safety

    @Test func aFailedClipCircleReadDrawsNoThumbnail() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1)]
        history.tracks = [track(d1)]
        history.circlesFail = true
        let days = model(history)
        await days.load()
        await days.thumbnailsSettled()
        #expect(days.clipCircles == nil)
        #expect(days.thumbnails.isEmpty)
        #expect(days.days.map(\.date) == [d1], "the row stays, without a thumbnail")
        history.circlesFail = false
        await days.load()
        await days.thumbnailsSettled()
        #expect(days.thumbnails[d1] != nil)
    }

    /// Round 2, ruling 5: a refresh that read the index before a deletion, which the hub confirmed before the
    /// refresh read pending deletions, does not publish the deleted day again.
    @Test func aRefreshBegunBeforeADeletionDoesNotRepublishTheDay() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1), summary(d2, speed: 40)]
        let days = model(history, deletions: FakeDeletions())
        await days.load()
        history.holdNextLoad()
        let refresh = Task { await days.load() }
        await until("the refresh to park after its index read") { history.parked }
        // Deleted from Map and confirmed at once: nothing is pending any more.
        history.index = [summary(d1)]
        history.holdNextLoad()  // parks the queued reread too, so the first read's publish can be seen
        await days.historyChanged(deletion: .day(d2))
        history.release()
        await until("the queued reread to park") { history.parked }
        #expect(days.days.map(\.date) == [d1], "the stale read published the deleted day")
        #expect(days.summary(today: today).fastest?.date == d1)
        history.release()
        await refresh.value
        #expect(days.days.map(\.date) == [d1])
    }

    /// Round 2, ruling 2: while an area deletion is unconfirmed the summary and the rows show "Updating"
    /// with no figures; they return once the hub confirms.
    @Test func anUnconfirmedAreaDeletionShowsUpdatingUntilConfirmed() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1), summary(d2, speed: 40)]
        let deletions = FakeDeletions()
        let circle = ZoneCircle(centre: Coordinate(latitude: 10.0045, longitude: 20), radiusMetres: 200)
        deletions.pendingTargets = [.area(circle)]
        let days = model(history, deletions: deletions)
        await days.load()
        #expect(days.summary(today: today).updating)
        #expect(days.days.allSatisfy { $0.figuresPending })
        #expect(DaysText.rowLabel(days.days[0]).hasSuffix("Updating"))
        deletions.pendingTargets = []
        await days.load()
        #expect(!days.summary(today: today).updating)
        #expect(days.summary(today: today).fastest?.date == d2)
    }

    /// A local area deletion marks the shown figures at once, offline included.
    @Test func aLocalAreaDeletionShowsUpdatingAtOnce() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1)]
        let days = model(history)
        await days.load()
        history.daysFail = true
        await days.historyChanged(deletion: .area(ZoneCircle(centre: Coordinate(latitude: 10, longitude: 20), radiusMetres: 50)))
        #expect(days.summary(today: today).updating)
    }

    /// Round 2, ruling 1: a second zone saved while the first zone's read is stalled clips the thumbnails at
    /// once; a draw uses the circles current when it is drawn, not a queued event.
    @Test func aSecondZoneSavedDuringAStalledReadClipsTheThumbnails() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1)]
        history.tracks = [track(d1)]
        let zones = StreamZones()
        let days = model(history, zones: zones)
        await days.load()
        await days.thumbnailsSettled()
        history.holdNextIndex()
        let follow = Task { await days.followZones() }
        let first = ZoneCircle(centre: Coordinate(latitude: 10.002, longitude: 20), radiusMetres: 100)
        let second = ZoneCircle(centre: Coordinate(latitude: 10.007, longitude: 20), radiusMetres: 100)
        zones.set([Zone(id: UUID(), name: "Home", circle: first)])
        await until("the first zone to reach the clip circles") { days.clipCircles?.contains(first) == true }
        zones.set([Zone(id: UUID(), name: "Home", circle: first), Zone(id: UUID(), name: "Work", circle: second)])
        await until("the second zone to reach the clip circles") { days.clipCircles?.contains(second) == true }
        await days.thumbnailsSettled()
        let set = ZoneSet(circles: [first, second])
        let points = days.thumbnails[d1]?.flatMap(\.points) ?? []
        #expect(days.thumbnails[d1]?.count == 3, "the route is cut at both zones")
        #expect(!points.isEmpty && points.allSatisfy { (set.distanceToEdge($0) ?? 0) > -0.01 })
        history.release()
        follow.cancel()
        zones.finish()
    }

    // MARK: Notification tap

    @Test func aSuccessfulReArmKeepsTheRememberedContext() {
        #expect(AppModel.rearmSucceeded(restarted: true, permissionCause: nil))
        #expect(!AppModel.rearmSucceeded(restarted: false, permissionCause: nil), "blocked, or Location never answered")
        #expect(!AppModel.rearmSucceeded(restarted: true, permissionCause: .whileUsing))
    }
}

/// A scripted history: the index by window, the tracks and the clip circles, each able to fail; the next
/// index read or tracks read can be held until released.
private final class FakeDaysHistory: HistoryReading, @unchecked Sendable {
    struct Failed: Error {}
    private let lock = NSLock()
    private var state = State()
    private struct State {
        var index: [DaySummary] = []
        var tracks: [DayTrack] = []
        var daysFail = false
        var tracksFail = false
        var circlesFail = false
        var circles: [ZoneCircle] = []
        var windows: [(LocalDay, LocalDay)] = []
        var refuseLongRanges = false
        var holdIndex = false
        var hold = false
        var parked = false
        var held: CheckedContinuation<Void, Never>?
    }

    var index: [DaySummary] { get { lock.withLock { state.index } } set { lock.withLock { state.index = newValue } } }
    var tracks: [DayTrack] { get { lock.withLock { state.tracks } } set { lock.withLock { state.tracks = newValue } } }
    var daysFail: Bool { get { lock.withLock { state.daysFail } } set { lock.withLock { state.daysFail = newValue } } }
    var tracksFail: Bool { get { lock.withLock { state.tracksFail } } set { lock.withLock { state.tracksFail = newValue } } }
    var circlesFail: Bool { get { lock.withLock { state.circlesFail } } set { lock.withLock { state.circlesFail = newValue } } }
    var refuseLongRanges: Bool {
        get { lock.withLock { state.refuseLongRanges } } set { lock.withLock { state.refuseLongRanges = newValue } }
    }
    var windows: [(LocalDay, LocalDay)] { lock.withLock { state.windows } }
    var parked: Bool { lock.withLock { state.parked } }

    /// Parks the next tracks read (a load whose index is already read).
    func holdNextLoad() { lock.withLock { state.hold = true } }
    /// Parks the next index read.
    func holdNextIndex() { lock.withLock { state.holdIndex = true } }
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

    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> {
        let (hold, refuse) = lock.withLock {
            state.windows.append((start, end))
            defer { state.holdIndex = false }
            return (state.holdIndex, state.refuseLongRanges && end.year - start.year > 10)
        }
        if hold { await park() }
        if refuse { throw HubError.rejected(status: 400, code: "invalid_query", message: "at most 3660 days") }
        let (fail, index) = lock.withLock { (state.daysFail, state.index) }
        if fail { throw Failed() }
        return HistoryValue(value: index.filter { start <= $0.date && $0.date <= end }, origin: .hub, fetchedAt: Date())
    }

    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> { throw Failed() }

    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> {
        let hold = lock.withLock {
            defer { state.hold = false }
            return state.hold
        }
        if hold { await park() }
        let (fail, tracks) = lock.withLock { (state.tracksFail, state.tracks) }
        if fail { throw Failed() }
        return HistoryValue(value: TrackSet(period: period, level: level, days: tracks), origin: .hub, fetchedAt: Date())
    }

    func clipCircles() async throws -> [ZoneCircle] {
        let (fail, circles) = lock.withLock { (state.circlesFail, state.circles) }
        if fail { throw Failed() }
        return circles
    }

    func invalidate(after target: DeletionTarget) async {}
}

private final class FakeDeletions: DeletionCoordinator, @unchecked Sendable {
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
private final class StreamZones: ZoneStoring, @unchecked Sendable {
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
