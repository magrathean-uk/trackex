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

    @Test("The spoken form follows the same split")
    func spokenDurations() {
        #expect(DayFormat.durationSpoken(30) == "less than a minute")
        #expect(DayFormat.durationSpoken(3_600) == "1 hour")
        #expect(DayFormat.durationSpoken(7_200 + 60) == "2 hours 1 minute")
        #expect(DayFormat.durationSpoken(0) == "0 minutes")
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

    @Test("Edges are shown with the precision the conversion needs, so a boundary reads true")
    func preciseEdges() {
        let uk = Locale(identifier: "en_GB")
        #expect(SpeedBandScale.preciseEdgeLabels(locale: uk) == ["4.3", "9.3", "21.7", "55.9"])
        let metric = Locale(identifier: "de_DE")
        #expect(SpeedBandScale.preciseEdgeLabels(locale: metric) == ["7", "15", "35", "90"])
        let ukEdges = SpeedBandScale.preciseEdgeLabels(locale: uk), metricEdges = SpeedBandScale.preciseEdgeLabels(locale: metric)
        #expect(SpeedBand.allCases.map { SpeedBandRows.range($0, edges: ukEdges, locale: uk) }
            == ["Under 4.3 mph", "4.3 to <9.3 mph", "9.3 to <21.7 mph", "21.7 to <55.9 mph", "55.9+ mph"])
        #expect(SpeedBand.allCases.map { SpeedBandRows.range($0, edges: metricEdges, locale: metric) }
            == ["Under 7 km/h", "7 to <15 km/h", "15 to <35 km/h", "35 to <90 km/h", "90+ km/h"])
        #expect(SpeedBandRows.rowSpoken(.fast, edges: ukEdges, locale: uk) == "Fast, 55.9 miles per hour and over")
    }

    @Test("A displayed edge is within rounding of the true edge, and classifies the speeds either side")
    func edgesMatchClassification() throws {
        let uk = Locale(identifier: "en_GB")
        let labels = SpeedBandScale.preciseEdgeLabels(locale: uk)
        for (index, edge) in TrackexRoute.bandEdges.enumerated() {
            let shown = try #require(Double(labels[index]))
            #expect(abs(shown - DayFormat.speedValue(edge, locale: uk)) < 0.05)
            #expect(TrackexRoute.band(for: edge - 0.001)?.rawValue == index)
            #expect(TrackexRoute.band(for: edge + 0.001)?.rawValue == index + 1)
        }
        // 4 mph (1.79 m/s) is walk; the first edge is 4.3 mph, so "Under 4 mph" would have been wrong at 4.2.
        #expect(TrackexRoute.band(for: 4.2 / 2.236_936) == .walk)
    }

    @Test("Miles are said to be rounded; km/h, the unit bands are set in, is not")
    func approximationNote() {
        #expect(SpeedKeyText.approximation(locale: Locale(identifier: "en_GB")) == "Bands are set in km/h, so mph figures are rounded.")
        #expect(SpeedKeyText.approximation(locale: Locale(identifier: "de_DE")) == nil)
    }

    @Test("The key tells stretch colour, measured speed and unknown speed apart")
    func keyExplains() {
        let notes = [SpeedKeyText.stretchColour, SpeedKeyText.chartReading, SpeedKeyText.unknownSpeed]
        #expect(Set(notes).count == 3)
        #expect(SpeedKeyText.stretchColour.contains("stretch"))
        #expect(SpeedKeyText.chartReading.contains("recorded"))
        #expect(SpeedKeyText.unknownSpeed.contains("zero"))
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
