import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// #306: one duration rule, fixed civil dates, band edges that say how they were rounded, and totals that name
/// what they count.
@Suite("Day label rules")
struct DayLabelRulesTests {
    @Test("Under a minute, whole hours and mixed hours follow one rule")
    func durations() {
        #expect(DayFormat.duration(0) == "0 min")
        #expect(DayFormat.duration(30) == "<1 min")
        #expect(DayFormat.duration(59.4) == "<1 min")
        #expect(DayFormat.duration(60) == "1 min")
        #expect(DayFormat.duration(2_700) == "45 min")
        #expect(DayFormat.duration(3_600) == "1 h")
        #expect(DayFormat.duration(7_200) == "2 h")
        #expect(DayFormat.duration(3_660) == "1 h 1 min")
        #expect(DayFormat.duration(75 * 60) == "1 h 15 min")
        #expect(DayFormat.duration(-5) == "0 min")
    }

    @Test("A civil day keeps its date, in every form, across month and year boundaries and leap days")
    func civilDates() throws {
        struct Case {
            let text: String, row: String, full: String, short: String
        }
        let cases = [
            Case(text: "2026-11-30", row: "Mon 30 Nov", full: "Monday 30 November 2026", short: "30 Nov 2026"),
            Case(text: "2026-12-01", row: "Tue 1 Dec", full: "Tuesday 1 December 2026", short: "1 Dec 2026"),
            Case(text: "2027-01-01", row: "Fri 1 Jan", full: "Friday 1 January 2027", short: "1 Jan 2027"),
            Case(text: "2028-02-29", row: "Tue 29 Feb", full: "Tuesday 29 February 2028", short: "29 Feb 2028")
        ]
        for item in cases {
            let day = try #require(LocalDay(item.text))
            #expect(TrackexDateText.rowDate(day) == item.row)
            #expect(TrackexDateText.fullDate(day) == item.full)
            #expect(TrackexDateText.shortDate(day) == item.short)
        }
        #expect(TrackexDateText.monthTitle(year: 2026, month: 11) == "November 2026")
    }
}

@MainActor
@Suite("Day figures scope")
struct DayFiguresScopeTests {
    @Test("Totals name what they count only when something filters the line")
    func notes() {
        #expect(DayCoverage.figuresNote(zones: false, deletedAreas: false) == nil)
        let zones = DayCoverage.figuresNote(zones: true, deletedAreas: false)
        #expect(zones?.contains("whole recorded day") == true)
        #expect(zones?.contains("zones") == true)
        let areas = DayCoverage.figuresNote(zones: false, deletedAreas: true)
        #expect(areas?.contains("deleted areas") == true)
        #expect(areas?.contains("zones") == false)
        let both = DayCoverage.figuresNote(zones: true, deletedAreas: true)
        #expect(both?.contains("zones") == true && both?.contains("deleted areas") == true)
    }

    @Test("A day read under a zone carries the note")
    func modelCarriesIt() async {
        let model = DayModel(
            day: LocalDay("2026-11-13")!, history: ChartsHistory(points: ChartsFixture.steady),
            deletions: ChartsDeletions(script: []))
        await model.load()
        #expect(model.coverage.figuresNote?.contains("zones") == true)
    }
}
