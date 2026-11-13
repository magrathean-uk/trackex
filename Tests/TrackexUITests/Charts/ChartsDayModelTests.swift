import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

private struct ChartsStubError: Error {}

private actor ChartsHistory: HistoryReading {
    var points: [Point]
    var failing = false
    var failClip = false
    var origin: HistoryOrigin = .hub
    private(set) var invalidated: [DeletionTarget] = []

    init(points: [Point]) { self.points = points }
    func setFailing(_ value: Bool) { failing = value }
    func setFailClip(_ value: Bool) { failClip = value }
    func setOrigin(_ value: HistoryOrigin) { origin = value }

    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> { throw ChartsStubError() }
    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> {
        if failing { throw ChartsStubError() }
        return HistoryValue(value: DayDetail(date: date, points: points), origin: origin, fetchedAt: Date())
    }
    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> { throw ChartsStubError() }
    func clipCircles() async throws -> [ZoneCircle] {
        if failClip { throw ChartsStubError() }
        return [ZoneCircle(centre: Coordinate(latitude: 51, longitude: 0), radiusMetres: 50)]
    }
    func invalidate(after target: DeletionTarget) async { invalidated.append(target) }
}

private actor ChartsDeletions: DeletionCoordinator {
    var script: [DeletionState]
    var failDelete = false
    private(set) var targets: [DeletionTarget] = []

    init(script: [DeletionState]) { self.script = script }
    func setFailDelete(_ value: Bool) { failDelete = value }

    func delete(_ target: DeletionTarget) async throws -> DeletionTicket {
        if failDelete { throw ChartsStubError() }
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
    func pending() async throws -> [DeletionTicket] { [] }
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
        script: [DeletionState] = [.pending(localDeleted: 11), .confirmed(localDeleted: 11, hubDeleted: 11)]
    ) -> Rig {
        let history = ChartsHistory(points: ChartsFixture.steady)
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
        await model.confirmDelete()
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
        await history.setFailing(true)
        await model.load()
        if case .failed = model.phase {} else { Issue.record("expected a failed phase") }
    }

    @Test("An unreadable days list leaves no neighbours and does not fail the day")
    func neighboursFailSoft() async {
        let rig = make()
        let model = rig.model
        await model.load()
        await model.loadNeighbours()
        #expect(model.previousDay == nil)
        #expect(model.nextDay == nil)
        #expect(model.phase == .ready)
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
        await model.confirmDelete()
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
        await model.confirmDelete()
        #expect(model.deletion == .pending)
        #expect(model.deletionBanner == "Deletion pending on hub")
        #expect(model.dayIsGone)
        #expect(await history.invalidated.isEmpty)
    }

    @Test("Without the confirming step nothing is deleted, and cancel returns to idle")
    func needsConfirmation() async {
        let rig = make()
        let model = rig.model
        let deletions = rig.deletions
        await model.load()
        await model.confirmDelete()
        #expect(await deletions.targets.isEmpty)
        model.askToDelete()
        model.cancelDelete()
        #expect(model.deletion == .idle)
    }

    @Test("A failed local delete keeps the day on screen and allows another try")
    func localFailure() async {
        let rig = make()
        let model = rig.model
        let deletions = rig.deletions
        await deletions.setFailDelete(true)
        await model.load()
        model.askToDelete()
        await model.confirmDelete()
        if case .failed = model.deletion {} else { Issue.record("expected a failed deletion") }
        #expect(!model.dayIsGone)
        #expect(model.deletionBanner != nil)
        model.askToDelete()
        #expect(model.deletion == .confirming)
    }

    @Test("A quarantined deletion reports the code and leaves the day gone on this phone")
    func quarantined() async {
        let rig = make(script: [.pending(localDeleted: 11), .quarantined(localDeleted: 11, errorCode: "bad_request")])
        let model = rig.model
        let history = rig.history
        await model.load()
        model.askToDelete()
        await model.confirmDelete()
        #expect(model.deletionBanner?.contains("bad_request") == true)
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
