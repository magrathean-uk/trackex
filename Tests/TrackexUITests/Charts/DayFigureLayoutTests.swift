import Testing
@testable import TrackexUI

@Suite("Day figure layout")
struct DayFigureLayoutTests {
    @Test func fourReadingsMakeTwoByTwo() {
        let rows = DayFigureLayout.rows(["distance", "duration", "max", "mean"], columns: 2)
        #expect(rows == [["distance", "duration"], ["max", "mean"]])
    }

    @Test func oneColumnWhenTheReadingsNeedTheWidth() {
        #expect(DayFigureLayout.rows([1, 2, 3, 4], columns: 1) == [[1], [2], [3], [4]])
    }

    @Test func aShortLastRowAndNoRows() {
        #expect(DayFigureLayout.rows([1, 2, 3], columns: 2) == [[1, 2], [3]])
        #expect(DayFigureLayout.rows([Int](), columns: 2).isEmpty)
        #expect(DayFigureLayout.rows([1, 2], columns: 0) == [[1], [2]])
    }

    @Test func durationIsSpokenInWords() {
        #expect(DayFormat.durationSpoken(75 * 60) == "1 hour 15 minutes")
        #expect(DayFormat.durationSpoken(2 * 3600 + 60) == "2 hours 1 minute")
        #expect(DayFormat.durationSpoken(60) == "1 minute")
        #expect(DayFormat.durationSpoken(0) == "0 minutes")
        #expect(DayFormat.duration(75 * 60) == "1 h 15 min")
    }
}
