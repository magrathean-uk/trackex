import CoreGraphics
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

@Suite("Day strip layout")
struct DayStripLayoutTests {
    @Test func clearanceFollowsTheMeasuredStrip() {
        let tall = DayStripLayout.clearance(stripHeight: 600)
        let expected: CGFloat = 600 + TTLayout.dayStripBottomInset + DayStripLayout.attributionGap
        #expect(abs(tall - expected) < 0.001)
        #expect(tall > DayStripLayout.clearance(stripHeight: 120))
    }

    /// The strip (handle, body and padding) always fits under the top chrome, so the largest text never
    /// pushes it over the pill; the body scrolls instead.
    @Test(arguments: [(568.0, 160.0), (667, 260), (852, 300), (932, 300)])
    func stripStaysBelowTheTopChrome(screen: Double, handle: Double) {
        let body = DayStripLayout.maxBodyHeight(screenHeight: screen, handleHeight: handle, topClearance: 120)
        let strip = handle + body + TTSpace.s + TTSpace.l + TTSpace.m
        let top = screen - DayStripLayout.clearance(stripHeight: strip) + DayStripLayout.attributionGap
        // Only the minimum body floor may break this, on a screen too short for any scrolling body.
        if body > DayStripLayout.minimumBodyHeight { #expect(top >= 120 - 0.001) }
        #expect(body >= DayStripLayout.minimumBodyHeight)
    }

    @Test func aTallScreenLeavesRoomForTheFullBody() {
        #expect(DayStripLayout.maxBodyHeight(screenHeight: 932, handleHeight: 120, topClearance: 120) > 500)
    }
}
