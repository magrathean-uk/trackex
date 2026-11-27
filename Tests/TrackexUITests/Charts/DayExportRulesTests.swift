import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// History whose zones and deleted areas change while a day stays open.
private actor EditedHistory: HistoryReading {
    var circles: [ZoneCircle] = []
    var areas: [PurgedArea] = []

    func set(circles: [ZoneCircle], areas: [PurgedArea]) {
        self.circles = circles
        self.areas = areas
    }

    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> { throw ChartsStubError() }
    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> {
        HistoryValue(value: DayDetail(date: date, points: ChartsFixture.steady), origin: .hub, fetchedAt: Date())
    }
    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> { throw ChartsStubError() }
    func clipCircles() async throws -> [ZoneCircle] { circles }
    func purgedAreas() async throws -> [PurgedArea] { areas }
    func invalidate(after target: DeletionTarget) async {}
}

/// The next export after a zone or area change while Day is open uses the new rules (#211).
@MainActor @Suite struct DayExportRulesTests {
    @Test func aZoneSavedWhileTheDayIsOpenReachesTheNextExport() async throws {
        let history = EditedHistory()
        let model = DayModel(day: LocalDay("2026-11-13")!, history: history, deletions: ChartsDeletions(script: []))
        await model.load()
        #expect(model.clipCircles.isEmpty)

        let zone = ZoneCircle(centre: Coordinate(latitude: 51, longitude: 0), radiusMetres: 80)
        let area = PurgedArea(circle: zone, deletedAt: Date(timeIntervalSince1970: 1_800_000_000), confirmedAt: nil)
        await history.set(circles: [zone], areas: [area])

        let rules = try await model.currentClipRules()
        #expect(rules.clipCircles == [zone])
        #expect(rules.purgedAreas == [area])
    }
}
