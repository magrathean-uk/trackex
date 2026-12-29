import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// #193: the speed chart is built in one pass over the split route, from points in any order.
@Suite("Speed chart order and extremes")
struct SpeedChartOrderTests {
    private let metric = Locale(identifier: "en_IE")

    private func point(_ seconds: Double, speed: Double, offset: Int = 0, event: PointEvent? = nil) -> Point {
        var point = ChartsFixture.point(seconds, east: seconds * 2, speed: speed, event: event)
        point.utcOffsetMinutes = offset
        return point
    }

    private func expectSame(_ a: TrackexSeriesCanvas.Model, _ b: TrackexSeriesCanvas.Model) {
        #expect(a.series.map(\.runs) == b.series.map(\.runs))
        #expect(a.series.map(\.segmentColours) == b.series.map(\.segmentColours))
        #expect(a.xDomain == b.xDomain && a.primaryDomain == b.primaryDomain)
        #expect(a.xLabels == b.xLabels && a.yLabels == b.yLabels)
        #expect(a.accessibilitySummary == b.accessibilitySummary)
        for seconds in stride(from: 0.0, through: 4_000, by: 7) {
            #expect(a.readout?(seconds / 3600) == b.readout?(seconds / 3600))
        }
    }

    @Test("Points in any order give the same chart")
    func anyOrder() throws {
        // Two runs either side of an unknown speed, then a gap over the segment limit and an offset change.
        var points = (0..<60).map { point(Double($0) * 10, speed: Double($0 % 12) * 2) }
        points[30].speed = -1
        points += (0..<60).map { point(3_000 + Double($0) * 10, speed: 3, offset: 60) }
        let chart = try #require(SpeedChartModel.make(points: points, locale: metric))
        #expect(chart.series[0].runs.map(\.count) == [30, 29, 60])
        expectSame(chart, try #require(SpeedChartModel.make(points: points.reversed(), locale: metric)))
        let interleaved = points.indices.sorted { ($0 % 7, $0) < ($1 % 7, $1) }.map { points[$0] }
        expectSame(chart, try #require(SpeedChartModel.make(points: interleaved, locale: metric)))
    }

    @Test("A visit before the first fix starts the axis in its own clock, though it is no part of a run")
    func aVisitStartsTheAxis() throws {
        let points = (0...6).map { point(600 + Double($0) * 10, speed: 5, offset: 60) } + [point(0, speed: 5, event: .left)]
        let chart = try #require(SpeedChartModel.make(points: points, locale: metric))
        #expect(chart.series[0].runs.map(\.count) == [7])
        #expect(abs((chart.series[0].runs[0].first?.x ?? 0) - 600.0 / 3600) < 1e-9)
        #expect(chart.xLabels.first?.text == DayFormat.clock(ChartsFixture.start, offsetMinutes: 0, locale: metric))
        // Every readable sample has one offset, so a reading does not name it.
        #expect(chart.readout?(630.0 / 3600)?.contains("UTC") == false)
    }

    @Test("Of several points at the first moment, the first given sets the start label's clock")
    func tiesKeepTheirOrder() throws {
        let later = (1...6).map { point(Double($0) * 100, speed: 5, offset: 60) }
        for (first, second) in [(0, 60), (60, 0)] {
            let ties = [point(0, speed: 5, offset: first), point(0, speed: 6, offset: second)]
            let chart = try #require(SpeedChartModel.make(points: later + ties, locale: metric))
            #expect(chart.xLabels.first?.text == DayFormat.clock(ChartsFixture.start, offsetMinutes: first, locale: metric))
        }
    }

    @Test("The middle label takes the clock of the nearest sample, also between two runs")
    func theMiddleLabelReadsAcrossRuns() throws {
        // The axis is 6,000 s long, so its middle, at 3,000 s, lies in the gap between the runs.
        for (endOfFirst, startOfSecond, offset) in [(2_900.0, 3_200.0, 0), (2_800, 3_100, 60), (2_900, 3_100, 0)] {
            let points = [point(0, speed: 5), point(endOfFirst, speed: 5), point(endOfFirst + 1, speed: -1)]
                + [point(startOfSecond, speed: 5, offset: 60), point(6_000, speed: 5, offset: 60)]
            let chart = try #require(SpeedChartModel.make(points: points, locale: metric))
            let middle = DayFormat.clock(ChartsFixture.start.addingTimeInterval(3_000), offsetMinutes: offset, locale: metric)
            #expect(chart.xLabels.map(\.position) == [0, 3_000.0 / 3600, 6_000.0 / 3600])
            #expect(chart.xLabels[1].text == middle, "\(endOfFirst) and \(startOfSecond)")
        }
    }

    @Test("Many points of unknown speed, or only visits, give no chart")
    func nothingReadable() {
        #expect(SpeedChartModel.make(points: (0..<20).map { point(Double($0) * 10, speed: -1) }, locale: metric) == nil)
        #expect(SpeedChartModel.make(points: [point(0, speed: 5, event: .arrived), point(9, speed: 5, event: .left)]) == nil)
    }
}
