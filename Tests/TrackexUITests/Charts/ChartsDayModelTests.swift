import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

struct ChartsStubError: Error {}

actor ChartsHistory: HistoryReading {
    var points: [Point]
    var failing = false
    var failClip = false
    var failDays = false
    private var wholeIndexOnly = false
    var dayList: [DaySummary] = []
    private(set) var dayRequests: [(from: LocalDay, to: LocalDay)] = []
    var origin: HistoryOrigin = .hub
    var cause: HistoryCacheCause?
    private(set) var invalidated: [DeletionTarget] = []

    init(points: [Point]) { self.points = points }
    func setFailing(_ value: Bool) { failing = value }
    func setFailClip(_ value: Bool) { failClip = value }
    func setFailDays(_ value: Bool) { failDays = value }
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
        if failing { throw ChartsStubError() }
        return HistoryValue(value: DayDetail(date: date, points: points), origin: origin, fetchedAt: Date(), cacheCause: cause)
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
}

private struct Rig {
    let model: DayModel
    let history: ChartsHistory
    let deletions: ChartsDeletions
}

@MainActor
@Suite("Charts day model")
struct ChartsDayModelTests {
    private let day = LocalDay("2026-11-13")!

    private func make(
        script: [DeletionState] = [.pending(localDeleted: 11), .confirmed(localDeleted: 11, hubDeleted: 11)],
        points: [Point] = ChartsFixture.steady
    ) -> Rig {
        let history = ChartsHistory(points: points)
        let deletions = ChartsDeletions(script: script)
        return Rig(model: DayModel(day: day, history: history, deletions: deletions), history: history, deletions: deletions)
    }

    @Test("Loading fills route, figures, chart and clip circles")
    func load() async {
        let rig = make()
        let model = rig.model
        await model.load()
        #expect(model.phase == .ready)
        #expect(model.lines.count == 1)
        #expect(model.chart != nil)
        #expect(model.clipCircles.count == 1)
        #expect(abs(model.stats.distanceMetres - 1000) < 1)
        #expect(!model.fromCache)
    }

    @Test("The chart follows the units locale, before and after loading")
    func chartFollowsUnitsLocale() async {
        let model = make().model
        model.unitsLocale = Locale(identifier: "de_DE")
        await model.load()
        #expect(model.chart?.accessibilitySummary.contains("kilometres per hour") == true)
        model.unitsLocale = Locale(identifier: "en_GB")
        #expect(model.chart?.accessibilitySummary.contains("miles per hour") == true)
        model.unitsLocale = Locale(identifier: "de_DE")
        #expect(model.chart?.accessibilitySummary.contains("kilometres per hour") == true)
    }

    @Test("A failed clip-circle read fails the load and shows no route")
    func clipFailureFailsClosed() async {
        let rig = make()
        let model = rig.model
        await rig.history.setFailClip(true)
        await model.load()
        guard case .failed = model.phase else { Issue.record("expected failed"); return }
        #expect(model.lines.isEmpty)
        #expect(model.clipCircles.isEmpty)
    }

    @Test("Cancel only acts while the question is open")
    func cancelAfterConfirmDoesNothing() async {
        let rig = make()
        let model = rig.model
        await model.load()
        model.askToDelete()
        await model.confirmDelete()?.value
        model.cancelDelete()
        #expect(model.deletion == .confirmed)
        #expect(model.dayIsGone)
    }

    @Test("A cached read is flagged and a failed read reports")
    func cacheAndFailure() async {
        let rig = make()
        let model = rig.model
        let history = rig.history
        await history.setOrigin(.cache)
        await model.load()
        #expect(model.fromCache)
        #expect(model.cacheCause == .unreachable)
        await history.setCause(.unauthorized)
        await model.load()
        #expect(model.cacheCause?.dayCaption == "Saved copy, pairing expired")
        await history.setOrigin(.hub)
        await model.load()
        #expect(model.cacheCause == nil)
        await history.setFailing(true)
        await model.load()
        if case .failed = model.phase {} else { Issue.record("expected a failed phase") }
    }

    @Test("An unreadable days list leaves no neighbours and does not fail the day")
    func neighboursFailSoft() async {
        let rig = make()
        let model = rig.model
        await rig.history.setFailDays(true)
        await model.load()
        await model.loadNeighbours()
        #expect(model.previousDay == nil)
        #expect(model.nextDay == nil)
        #expect(model.phase == .ready)
    }

    @Test func neighboursUseTheSavedWholeIndex() async throws {
        let rig = make()
        let previous = try #require(LocalDay("2026-11-12"))
        let next = try #require(LocalDay("2028-01-01"))
        await rig.history.setOrigin(.cache)
        await rig.history.serveOnlyTheWholeIndex()
        await rig.history.setDayList([previous, next].map {
            DaySummary(date: $0, distanceMetres: 0, durationSeconds: 0, maxSpeed: nil, pointCount: 1)
        })

        await rig.model.loadNeighbours()

        #expect(rig.model.previousDay == previous)
        #expect(rig.model.nextDay == next)
    }

    @Test("An older hub finds neighbours in windows of at most 3660 days")
    func neighboursWindowed() async {
        let rig = make()
        let model = rig.model
        func summary(_ text: String, points: Int = 10) -> DaySummary {
            DaySummary(date: LocalDay(text)!, distanceMetres: 100, durationSeconds: 60, maxSpeed: 1, pointCount: points)
        }
        // One neighbour in an earlier window (2003), one in the same year, an empty day that is skipped.
        await rig.history.setDayList([
            summary("2003-05-01"), summary("2026-11-12", points: 0), summary("2026-11-13"), summary("2026-11-20")
        ])
        await model.load()
        await model.loadNeighbours()
        #expect(model.previousDay == LocalDay("2003-05-01"))
        #expect(model.nextDay == LocalDay("2026-11-20"))
        let requests = await rig.history.dayRequests
        #expect(requests.count >= 3)
        #expect(requests.first?.from == LocalDay("0001-01-01"))
        #expect(requests.first?.to == LocalDay("9999-12-31"))
        #expect(requests.dropFirst().allSatisfy { ChartsFixture.dayNumber($0.to) - ChartsFixture.dayNumber($0.from) + 1 <= 3660 })
    }

    @Test("A day before 2000 is found, and is a neighbour of the first later day")
    func neighboursBefore2000() async throws {
        func summary(_ text: String) -> DaySummary {
            DaySummary(date: LocalDay(text)!, distanceMetres: 100, durationSeconds: 60, maxSpeed: 1, pointCount: 10)
        }
        let list = [summary("1975-06-01"), summary("1999-06-01"), summary("2001-03-05")]
        let old = ChartsHistory(points: ChartsFixture.steady)
        await old.setDayList(list)
        let oldModel = DayModel(day: LocalDay("1999-06-01")!, history: old, deletions: ChartsDeletions(script: []))
        await oldModel.loadNeighbours()
        #expect(oldModel.previousDay == LocalDay("1975-06-01"))
        #expect(oldModel.nextDay == LocalDay("2001-03-05"))

        let later = ChartsHistory(points: ChartsFixture.steady)
        await later.setDayList(list)
        let laterModel = DayModel(day: LocalDay("2001-03-05")!, history: later, deletions: ChartsDeletions(script: []))
        await laterModel.loadNeighbours()
        #expect(laterModel.previousDay == LocalDay("1999-06-01"))

        let first = ChartsHistory(points: ChartsFixture.steady)
        await first.setDayList(list)
        let firstModel = DayModel(day: LocalDay("1975-06-01")!, history: first, deletions: ChartsDeletions(script: []))
        await firstModel.loadNeighbours()
        #expect(firstModel.previousDay == nil)
        #expect(firstModel.nextDay == LocalDay("1999-06-01"))
    }

    @Test("Hidden watch points leave the route and figures but stay in the point count")
    func hiddenPointsAreNotDisplayed() async {
        // Phone every 10 s and a watch fix 5 s after each, 100 m apart in a line: the watch points are hidden.
        var points: [Point] = []
        for index in 0...10 {
            points.append(ChartsFixture.point(Double(index) * 10, east: Double(index) * 100, speed: 10))
            points.append(ChartsFixture.point(Double(index) * 10 + 5, east: Double(index) * 100 + 50, speed: 340.5, source: .watch))
        }
        let rig = make(points: points)
        let model = rig.model
        await model.load()
        #expect(model.stats.pointCount == points.count)
        #expect(model.lines.count == 1)
        #expect(abs(model.stats.distanceMetres - 1000) < 1)
        #expect(model.stats.maxSpeed == 10)
        #expect(model.points.count == points.count)
    }

    @Test("Delete asks once, deletes the day, shows pending then confirmed and invalidates the cache")
    func deleteFlow() async {
        let rig = make()
        let model = rig.model
        let history = rig.history
        let deletions = rig.deletions
        await model.load()
        model.askToDelete()
        #expect(model.deletion == .confirming)
        await model.confirmDelete()?.value
        #expect(await deletions.targets == [.day(day)])
        #expect(await history.invalidated == [.day(day)])
        #expect(model.deletion == .confirmed)
        #expect(model.dayIsGone)
        #expect(model.deletionBanner == "Deleted on the hub")
    }

    @Test("Until the hub confirms, the banner says deletion is pending on hub")
    func pendingBanner() async {
        let rig = make(script: [.pending(localDeleted: 11)])
        let model = rig.model
        let history = rig.history
        await model.load()
        model.askToDelete()
        await model.confirmDelete()?.value
        #expect(model.deletion == .pending)
        #expect(model.deletionBanner == "Deletion pending on hub")
        #expect(model.dayIsGone)
        #expect(await history.invalidated.isEmpty)
    }

    @Test("A failed local delete keeps the day on screen and allows another try")
    func localFailure() async {
        let rig = make()
        let model = rig.model
        let deletions = rig.deletions
        await deletions.setFailDelete(true)
        await model.load()
        model.askToDelete()
        await model.confirmDelete()?.value
        if case .failed = model.deletion {} else { Issue.record("expected a failed deletion") }
        #expect(!model.dayIsGone)
        #expect(model.deletionBanner != nil)
        model.askToDelete()
        #expect(model.deletion == .confirming)
    }

    @Test("Export is allowed only on a loaded day, and not while a deletion runs or after it")
    func exportGate() async {
        let rig = make(script: [.pending(localDeleted: 11)])
        let model = rig.model
        let deletions = rig.deletions
        #expect(!model.canExport)
        await model.load()
        #expect(model.canExport)
        await deletions.setHoldDelete(true)
        model.askToDelete()
        let task = model.confirmDelete()
        await deletions.waitUntilHeld()
        #expect(model.deletion == .running)
        #expect(!model.canExport)
        await deletions.release()
        await task?.value
        #expect(model.dayIsGone)
        #expect(!model.canExport)
    }

    @Test("A failed local delete leaves the day exportable")
    func exportAfterLocalFailure() async {
        let rig = make()
        let model = rig.model
        await rig.deletions.setFailDelete(true)
        await model.load()
        model.askToDelete()
        await model.confirmDelete()?.value
        #expect(model.canExport)
    }

    @Test("A refused deletion says the day is still on the hub and leaves it gone on this phone")
    func quarantined() async {
        let rig = make(script: [.pending(localDeleted: 11), .quarantined(localDeleted: 11, errorCode: "bad_request")])
        let model = rig.model
        let history = rig.history
        await model.load()
        model.askToDelete()
        await model.confirmDelete()?.value
        #expect(model.deletionBanner?.contains("still on the hub") == true)
        #expect(model.deletionBanner?.contains("Upload details in Status") == true)
        #expect(model.deletionBanner?.contains("bad_request") == false)
        #expect(model.dayIsGone)
        #expect(await history.invalidated.isEmpty)
    }
}

@Suite("Charts day neighbours")
struct ChartsDayNeighbourTests {
    private func day(_ text: String) -> LocalDay { LocalDay(text)! }

    @Test("Picks the nearest earlier and later day, skipping the day itself")
    func nearest() {
        let days = ["2026-11-01", "2026-11-05", "2026-11-09", "2026-11-12"].map(day)
        let result = DayNeighbours.around(day("2026-11-09"), in: days)
        #expect(result.previous == day("2026-11-05"))
        #expect(result.next == day("2026-11-12"))
    }

    @Test("Ends of the history have no neighbour on that side; an empty list has none")
    func ends() {
        let days = ["2026-11-01", "2026-11-05"].map(day)
        #expect(DayNeighbours.around(day("2026-11-01"), in: days).previous == nil)
        #expect(DayNeighbours.around(day("2026-11-05"), in: days).next == nil)
        let none = DayNeighbours.around(day("2026-11-05"), in: [])
        #expect(none.previous == nil && none.next == nil)
    }
}
