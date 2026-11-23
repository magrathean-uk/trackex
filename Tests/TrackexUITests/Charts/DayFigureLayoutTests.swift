import Testing
@testable import TrackexUI

@Suite("Day figure layout")
struct DayFigureLayoutTests {
    @Test func collapsedIsOneRowOfThree() {
        #expect(DayFigureLayout.rows(["distance", "duration", "max"], expanded: false) == [["distance", "duration", "max"]])
    }

    @Test func expandedIsATwoByTwoGrid() {
        let rows = DayFigureLayout.rows(["distance", "duration", "max", "mean"], expanded: true)
        #expect(rows == [["distance", "duration"], ["max", "mean"]])
    }

    @Test func aShortLastRowKeepsItsFigures() {
        #expect(DayFigureLayout.rows([1, 2, 3], expanded: true) == [[1, 2], [3]])
        #expect(DayFigureLayout.rows([Int](), expanded: true).isEmpty)
    }
}
