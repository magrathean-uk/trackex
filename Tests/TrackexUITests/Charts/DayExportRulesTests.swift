import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// History whose zones and deleted areas change while a day stays open, with a store-like rules revision.
private actor EditedHistory: HistoryReading {
    var circles: [ZoneCircle] = []
    var areas: [PurgedArea] = []
    var revision: Int64 = 1
    private let changes: AsyncStream<Int64>
    private let feed: AsyncStream<Int64>.Continuation

    init() {
        (changes, feed) = AsyncStream<Int64>.makeStream()
    }

    func set(circles: [ZoneCircle], areas: [PurgedArea]) {
        self.circles = circles
        self.areas = areas
        revision += 1
        feed.yield(revision)
    }

    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> { throw ChartsStubError() }
    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> {
        HistoryValue(value: DayDetail(date: date, points: ChartsFixture.steady), origin: .hub, fetchedAt: Date())
    }
    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> { throw ChartsStubError() }
    func clipCircles() async throws -> [ZoneCircle] { circles }
    func purgedAreas() async throws -> [PurgedArea] { areas }
    func clipRules() async throws -> ClipRules { ClipRules(circles: circles, purgedAreas: areas, revision: revision) }
    nonisolated func clipRuleChanges() -> AsyncStream<Int64> { changes }
    func invalidate(after target: DeletionTarget) async {}
}

/// A zone saved while Day is open reaches the drawn day and the next export (round 2 blocker 5, #211).
@MainActor @Suite struct DayExportRulesTests {
    private let zone = ZoneCircle(centre: Coordinate(latitude: 51, longitude: 0), radiusMetres: 80)

    @Test func aZoneSavedWhileTheDayIsOpenRedrawsItAndReachesTheExport() async throws {
        let history = EditedHistory()
        let model = DayModel(day: LocalDay("2026-11-13")!, history: history, deletions: ChartsDeletions(script: []))
        await model.load()
        #expect(model.clipCircles.isEmpty && model.rulesRevision == 1)
        let following = Task { await model.followRules() }
        defer { following.cancel() }

        let area = PurgedArea(circle: zone, deletedAt: Date(timeIntervalSince1970: 1_800_000_000), confirmedAt: nil)
        await history.set(circles: [zone], areas: [area])
        let deadline = Date().addingTimeInterval(5)
        while model.rulesRevision != 2, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }

        #expect(model.rulesRevision == 2)
        #expect(model.clipCircles == [zone] && model.purgedAreas == [area])
        #expect(!model.lines.isEmpty)
        let rules = try await model.currentClipRules()
        #expect(rules == ClipRules(circles: [zone], purgedAreas: [area], revision: 2))
    }
}
