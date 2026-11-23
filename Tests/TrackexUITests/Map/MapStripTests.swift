import Foundation
import SwiftUI
import Testing
import TrackexCore
@testable import TrackexUI

private let dates = ["2024-12-31", "2025-06-01", "2025-06-15", "2026-03-04", "2026-11-12", "2026-11-13"]

private func summary(_ date: String, _ metres: Double) -> DaySummary {
    DaySummary(date: MapFixture.day(date), distanceMetres: metres, durationSeconds: 600, maxSpeed: nil, pointCount: 10)
}

private let summaries = [
    summary("2024-12-31", 1000), summary("2025-06-01", 2500.5), summary("2025-06-15", 499.5),
    summary("2026-03-04", 4000), summary("2026-11-12", 1200), summary("2026-11-13", 800)
]

@MainActor
@Suite("Map time strip")
struct MapStripTests {
    private func loadedModel(summaries: [DaySummary] = summaries) async -> (MapModel, MapStubHistory) {
        let history = MapStubHistory(levels: [3: MapFixture.days(dates)])
        await history.setSummaries(summaries)
        let model = MapModel(history: history, zones: nil)
        await model.load()
        return (model, history)
    }

    @Test("Year and month distance totals are sums of the days list")
    func totals() {
        let distances = MapDistances(summaries)
        #expect(distances.year(2024) == 1000)
        #expect(distances.year(2025) == 3000)
        #expect(distances.year(2026) == 6000)
        #expect(distances.year(2023) == 0)
        #expect(distances.month(6, of: 2025) == 3000)
        #expect(distances.month(11, of: 2026) == 2000)
        #expect(distances.month(3, of: 2026) == 4000)
        #expect(distances.month(12, of: 2026) == 0)
        #expect(distances.day(MapFixture.day("2026-11-12")) == 1200)
        #expect(distances.longestMonth(of: 2026) == 4000)
        #expect(distances.longestDay(in: 11, of: 2026) == 1200)
        #expect(MapDistances().isEmpty && MapDistances([]).longestMonth(of: 2026) == 0)
    }

    @Test("The model reads the days list once over the loaded range and keeps its totals")
    func modelReadsDaysList() async {
        let (model, history) = await loadedModel()
        let calls = await history.dayCalls
        #expect(calls.count == 1)
        #expect(calls.first?.from == MapFixture.day("2024-12-31"))
        #expect(calls.first?.to == MapFixture.day("2026-11-13"))
        #expect(model.distances == MapDistances(summaries))
        #expect(model.years == [2024, 2025, 2026])

        await model.load()
        #expect(await history.dayCalls.count == 1, "a second load keeps the totals it has")
        await model.reload()
        #expect(await history.dayCalls.count == 2, "a reload reads the days list again")
    }

    @Test("A failed days list leaves the bars empty but the map ready, and a reload fills them")
    func daysListFailure() async {
        let history = MapStubHistory(levels: [3: MapFixture.days(dates)])
        await history.setSummaries(summaries)
        await history.setDaysFailing(true)
        let model = MapModel(history: history, zones: nil)
        await model.load()
        #expect(model.phase == .ready)
        #expect(model.distances.isEmpty)
        #expect(model.visibleDays.count == dates.count)

        await history.setDaysFailing(false)
        await model.reload()
        #expect(model.distances.year(2025) == 3000)
    }

    @Test("Ranges over ten years are read in windows inside the hub's 3660-day limit")
    func windows() {
        let first = MapFixture.day("2003-05-17")
        let last = MapFixture.day("2026-11-13")
        let windows = MapDistances.windows(from: first, to: last)
        #expect(windows.map { "\($0.0)...\($0.1)" } == [
            "2003-05-17...2012-12-31", "2013-01-01...2022-12-31", "2023-01-01...2026-11-13"
        ])
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        for (start, end) in windows {
            let from = calendar.date(from: DateComponents(year: start.year, month: start.month, day: start.day))!
            let to = calendar.date(from: DateComponents(year: end.year, month: end.month, day: end.day))!
            #expect(calendar.dateComponents([.day], from: from, to: to).day! + 1 <= 3660)
        }
        let one = MapFixture.day("2026-11-13")
        #expect(MapDistances.windows(from: one, to: one).map { "\($0.0)...\($0.1)" } == ["2026-11-13...2026-11-13"])
    }

    @Test("The strip chooses all time, a year, a month and a day from the cache without a request")
    func choicesRedrawFromCache() async {
        let (model, history) = await loadedModel()
        let before = await history.callCount
        var revision = model.contentRevision

        model.choose(year: 2025)
        #expect(model.filter == MapPeriodFilter(period: .year, anchor: MapFixture.day("2025-06-15")))
        #expect(model.visibleDays.map(\.date.description) == ["2025-06-01", "2025-06-15"])
        #expect(model.contentRevision > revision)
        revision = model.contentRevision

        model.choose(month: 6)
        #expect(model.filter == MapPeriodFilter(period: .month, anchor: MapFixture.day("2025-06-15")))
        #expect(model.visibleDays.count == 2)

        model.choose(day: MapFixture.day("2025-06-01"))
        #expect(model.filter.period == .day)
        #expect(model.visibleDays.map(\.date.description) == ["2025-06-01"])
        #expect(model.contentRevision > revision)

        model.chooseAllTime()
        #expect(model.filter.period == .allTime)
        #expect(model.visibleDays.count == dates.count)

        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await history.callCount == before)
    }

    @Test("Choices without history are ignored")
    func emptyChoicesIgnored() async {
        let (model, _) = await loadedModel()
        let start = model.filter

        model.choose(month: 6)
        #expect(model.filter == start, "a month needs a chosen year")
        model.choose(year: 2019)
        #expect(model.filter == start)
        model.choose(year: 2026)
        let year = model.filter
        model.choose(month: 7)
        #expect(model.filter == year)
        model.choose(day: MapFixture.day("2026-11-01"))
        #expect(model.filter == year)
        #expect(!model.hasData(year: 2026, month: 7))
        #expect(model.hasData(year: 2026, month: 11))
    }

    @Test("A map tap while the strip is open closes it and opens no day")
    func mapTapClosesStrip() async {
        let (model, _) = await loadedModel()
        let onLine = MapFixture.coordinate(300, 0)
        model.isStripOpen = true
        #expect(model.open(at: onLine, toleranceMetres: 50) == nil)
        #expect(!model.isStripOpen)
        #expect(model.openedDay == nil)
        #expect(model.open(at: onLine, toleranceMetres: 50) == MapFixture.day("2024-12-31"))
    }

    @Test("VoiceOver's escape closes the open strip and asks for focus on the period, once")
    func escapeClosesStripAndRequestsPeriodFocus() async {
        let (model, _) = await loadedModel()
        model.escapeStrip()
        #expect(model.periodFocusRequest == 0)
        model.isStripOpen = true
        model.escapeStrip()
        #expect(!model.isStripOpen)
        #expect(model.periodFocusRequest == 1)
        model.escapeStrip()
        #expect(model.periodFocusRequest == 1)
    }

    @Test("Bars scale to the row's longest distance")
    func barFraction() {
        #expect(MapTimeStrip.fraction(1000, of: 4000) == 0.25)
        #expect(MapTimeStrip.fraction(4000, of: 4000) == 1)
        #expect(MapTimeStrip.fraction(10, of: 0) == 0)
        #expect(MapTimeStrip.fraction(-1, of: 10) == 0)
    }

    @Test("The calendar starts each month on the right weekday column")
    func calendarLayout() {
        // 1 November 2026 is a Sunday: six blanks in a Monday week, none in a Sunday week.
        #expect(MapStripCalendar.leadingBlanks(year: 2026, month: 11, firstWeekday: 2) == 6)
        #expect(MapStripCalendar.leadingBlanks(year: 2026, month: 11, firstWeekday: 1) == 0)
        // 1 June 2026 is a Monday.
        #expect(MapStripCalendar.leadingBlanks(year: 2026, month: 6, firstWeekday: 2) == 0)
        #expect(MapStripCalendar.days(year: 2024, month: 2).count == 29)
        #expect(MapStripCalendar.days(year: 2026, month: 11).count == 30)
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_GB")
        calendar.firstWeekday = 2
        #expect(MapStripCalendar.weekdayInitials(calendar) == ["M", "T", "W", "T", "F", "S", "S"])
        #expect(MapTimeStrip.monthSymbols(locale: Locale(identifier: "en_GB")).count == 12)
    }

    @Test("A calendar cell is spoken as the weekday, date and distance")
    func spokenCellLabel() {
        let day = MapFixture.day("2026-11-11")
        let metric = Locale(identifier: "en_IE")
        let british = Locale(identifier: "en_GB")
        #expect(MapStripCalendar.spokenLabel(day, metres: 12_400, locale: metric) == "Wednesday 11 November, 12.4 kilometres")
        #expect(MapStripCalendar.spokenLabel(day, metres: 1000, locale: metric) == "Wednesday 11 November, 1.0 kilometre")
        // The day screen shows miles in a UK locale; the spoken label follows it.
        #expect(MapStripCalendar.spokenLabel(day, metres: 12_400, locale: british) == "Wednesday 11 November, 7.7 miles")
        #expect(MapStripCalendar.spokenLabel(day, metres: 40, locale: british) == "Wednesday 11 November, 44 yards")
        #expect(MapStripCalendar.spokenLabel(day, metres: nil) == "Wednesday 11 November")
    }

    @Test("The pill's day count reads 1 day, n days, grouped")
    func dayCount() {
        let gb = Locale(identifier: "en_GB")
        #expect(MapBar<EmptyView>.dayCountText(1, locale: gb) == "1 day")
        #expect(MapBar<EmptyView>.dayCountText(0, locale: gb) == "0 days")
        #expect(MapBar<EmptyView>.dayCountText(1284, locale: gb) == "1,284 days")
    }
}
