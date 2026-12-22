import CoreGraphics
import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// #305: a scrub reads only inside a drawn run (or on a lone sample), a single-axis plot keeps its width, and a
/// drag chooses between scrubbing and scrolling.
@Suite("Speed chart scrub and plot")
struct ChartScrubGapTests {
    private let metric = Locale(identifier: "en_IE")

    private func point(_ seconds: Double, speed: Double) -> Point {
        ChartsFixture.point(seconds, east: seconds * 2, speed: speed)
    }

    private func hours(_ seconds: Double) -> Double { seconds / 3600 }

    @Test("A short unknown-speed gap between two runs reads nothing, and never a sample of the other run")
    func shortGapReadsNothing() throws {
        // Run A at 4 m/s (14 km/h) to 100 s, one unknown sample at 110 s, run B at 12 m/s (43 km/h) from 120 s.
        let first = stride(from: 0.0, through: 100, by: 10).map { point($0, speed: 4) }
        let second = stride(from: 120.0, through: 220, by: 10).map { point($0, speed: 12) }
        let model = try #require(SpeedChartModel.make(points: first + [point(110, speed: -1)] + second, locale: metric))
        let readout = try #require(model.readout)
        #expect(readout(hours(105)) == nil)
        #expect(readout(hours(110)) == nil)
        #expect(readout(hours(119)) == nil)
        let atEndOfFirst = try #require(readout(hours(100)))
        let atStartOfSecond = try #require(readout(hours(120)))
        #expect(atEndOfFirst.hasSuffix("14 km/h"))
        #expect(atStartOfSecond.hasSuffix("43 km/h"))
    }

    @Test("A break in recording is never bridged by a reading")
    func breakReadsNothing() throws {
        let first = stride(from: 0.0, through: 100, by: 10).map { point($0, speed: 4) }
        var second = stride(from: 130.0, through: 230, by: 10).map { point($0, speed: 4) }
        second[0].breakBefore = true
        let model = try #require(SpeedChartModel.make(points: first + second, locale: metric))
        #expect(model.series[0].runs.count == 2)
        let readout = try #require(model.readout)
        #expect(readout(hours(115)) == nil)
    }

    @Test("A real zero speed is a reading, not a gap")
    func zeroSpeedReads() throws {
        let still = stride(from: 0.0, through: 100, by: 10).map { point($0, speed: 0) }
        let model = try #require(SpeedChartModel.make(points: still, locale: metric))
        let readout = try #require(model.readout)
        let text = try #require(readout(hours(50)))
        #expect(text.hasSuffix("0 km/h"))
    }

    @Test("A lone sample reads only close to itself, and names its own time")
    func loneSampleReadsLocally() throws {
        let before = stride(from: 0.0, through: 40, by: 10).map { point($0, speed: 4) }
        let lone = [point(90, speed: -1), point(100, speed: 8), point(110, speed: -1)]
        let after = stride(from: 200.0, through: 240, by: 10).map { point($0, speed: 4) }
        let model = try #require(SpeedChartModel.make(points: before + lone + after, locale: metric))
        #expect(model.series[0].runs.contains { $0.count == 1 })
        let readout = try #require(model.readout)
        let text = try #require(readout(hours(100)))
        #expect(text.hasSuffix("29 km/h"))
        #expect(text.hasPrefix(DayFormat.clock(ChartsFixture.start.addingTimeInterval(100), offsetMinutes: 0, locale: metric)))
        #expect(readout(hours(130)) == nil)
        #expect(readout(hours(60)) == nil)
    }

    @Test("Inside a run the scrub snaps to that run's nearest sample")
    func snapsInsideARun() throws {
        let run = stride(from: 0.0, through: 100, by: 20).map { point($0, speed: Double(Int($0) / 20 + 1)) }
        let model = try #require(SpeedChartModel.make(points: run, locale: metric))
        let readout = try #require(model.readout)
        // 55 s is nearer the 60 s sample (4 m/s, 14 km/h) than the 40 s one (3 m/s, 11 km/h).
        let late = try #require(readout(hours(55)))
        let early = try #require(readout(hours(45)))
        #expect(late.hasSuffix("14 km/h"))
        #expect(early.hasSuffix("11 km/h"))
    }

    @Test("A first fix with no speed still labels the start in its own clock, not the later offset")
    func startLabelKeepsItsOwnOffset() throws {
        var first = ChartsFixture.point(0, east: 0, speed: -1)
        first.utcOffsetMinutes = 0
        let later = (1...6).map { index -> Point in
            var next = ChartsFixture.point(Double(index) * 600, east: Double(index) * 20, speed: 4)
            next.utcOffsetMinutes = 60
            return next
        }
        let model = try #require(SpeedChartModel.make(points: [first] + later, locale: metric))
        #expect(model.xLabels.first?.text == DayFormat.clock(ChartsFixture.start, offsetMinutes: 0, locale: metric))
    }

    // MARK: Plot room

    @Test("A single-axis plot gives the trailing gutter back to the data")
    func singleAxisKeepsWidth() {
        let single = ChartInsets.make(yLabelWidth: 22, hasSecondaryAxis: false)
        let dual = ChartInsets.make(yLabelWidth: 22, hasSecondaryAxis: true)
        #expect(single.right <= 12)
        #expect(dual.right == 40)
        #expect(single.plotWidth(in: 300) > 300 - 44 - 40 + 20)
        #expect(single.plotWidth(in: 300) > dual.plotWidth(in: 300))
    }

    @Test("The left inset follows the measured label, so large text is not cut")
    func leftInsetFollowsTheLabel() {
        let narrow = ChartInsets.make(yLabelWidth: 14, hasSecondaryAxis: false)
        let wide = ChartInsets.make(yLabelWidth: 60, hasSecondaryAxis: false)
        #expect(wide.left >= 60 + ChartInsets.labelGap)
        #expect(narrow.left >= 14 + ChartInsets.labelGap)
        #expect(narrow.left < wide.left)
        #expect(ChartInsets.make(yLabelWidth: 0, hasSecondaryAxis: false).left > 0)
        #expect(single(width: 20).plotWidth(in: 10) >= 1)
    }

    private func single(width: CGFloat) -> ChartInsets { ChartInsets.make(yLabelWidth: width, hasSecondaryAxis: false) }

    @Test("Only a series on the secondary axis reserves the right-hand gutter")
    func secondaryAxisDetection() throws {
        let model = try #require(SpeedChartModel.make(points: ChartsFixture.steady, locale: metric))
        #expect(!model.hasSecondaryAxis)
        let extra = TrackexSeriesCanvas.Series(id: "b", runs: [[CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 2)]], role: .motion, axis: .secondary)
        let both = TrackexSeriesCanvas.Model(
            series: model.series + [extra], xDomain: 0...1, primaryDomain: 0...10, accessibilitySummary: "")
        #expect(both.hasSecondaryAxis)
    }

    // MARK: Gesture direction

    @Test("A drag chooses once it passes the slop: horizontal scrubs, vertical scrolls")
    func dragIntent() {
        #expect(ChartDragIntent.resolve(CGSize(width: 3, height: 4)) == .undecided)
        #expect(ChartDragIntent.resolve(CGSize(width: 12, height: 2)) == .scrub)
        #expect(ChartDragIntent.resolve(CGSize(width: -12, height: 3)) == .scrub)
        #expect(ChartDragIntent.resolve(CGSize(width: 2, height: 14)) == .scroll)
        #expect(ChartDragIntent.resolve(CGSize(width: 10, height: -10)) == .scroll)
        #expect(ChartDragIntent.resolve(CGSize(width: 15, height: 10)) == .scrub)
    }
}
