import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

enum ChartsFixture {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)
    static let metresPerDegree = Contract.earthRadiusMetres * .pi / 180

    /// A point `seconds` after the start, `east` metres east of (51, 0).
    static func point(
        _ seconds: Double, east: Double = 0, speed: Double = 5, source: PointSource = .phone,
        event: PointEvent? = nil, breakBefore: Bool = false
    ) -> Point {
        Point(
            timestamp: start.addingTimeInterval(seconds), utcOffsetMinutes: 0, latitude: 51,
            longitude: east / (metresPerDegree * cos(51 * .pi / 180)), altitude: nil, horizontalAccuracy: 5,
            speed: speed, course: -1, source: source, event: event, breakBefore: breakBefore)
    }

    /// Whole days since 1970-01-01 of a local day (for range checks in fakes).
    static func dayNumber(_ day: LocalDay) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let date = calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day))!
        return Int(date.timeIntervalSince1970 / 86_400)
    }

    /// 100 s at 10 m/s: 1000 m.
    static let steady = (0...10).map { point(Double($0) * 10, east: Double($0) * 100, speed: 10) }
}

@Suite("Charts day stats")
struct ChartsDayStatsTests {
    @Test("Distance, duration, mean and max speed of one segment")
    func oneSegment() {
        let stats = DayStats(points: ChartsFixture.steady)
        #expect(abs(stats.distanceMetres - 1000) < 1)
        #expect(stats.durationSeconds == 100)
        #expect(abs((stats.meanSpeed ?? 0) - 10) < 0.01)
        #expect(stats.maxSpeed == 10)
    }

    @Test("A gap over 600 s adds neither distance nor time")
    func gapIsSkipped() {
        let points = [
            ChartsFixture.point(0), ChartsFixture.point(60, east: 100),
            ChartsFixture.point(1000, east: 5000), ChartsFixture.point(1060, east: 5100)
        ]
        let stats = DayStats(points: points)
        #expect(abs(stats.distanceMetres - 200) < 1)
        #expect(stats.durationSeconds == 120)
    }

    @Test("An empty day has no speeds and no distance")
    func empty() {
        let stats = DayStats(points: [])
        #expect(stats.distanceMetres == 0)
        #expect(stats.maxSpeed == nil)
        #expect(stats.meanSpeed == nil)
    }

    @Test("Unknown speeds are ignored for the maximum")
    func unknownSpeed() {
        let stats = DayStats(points: [ChartsFixture.point(0, speed: -1), ChartsFixture.point(10, east: 10, speed: -1)])
        #expect(stats.maxSpeed == nil)
        #expect(stats.meanSpeed != nil)
    }

    @Test("Segments split at break, visit point, gap and source switch; visit points are never in one")
    func segmentRules() {
        let points = [
            ChartsFixture.point(0), ChartsFixture.point(10, event: .arrived),
            ChartsFixture.point(20), ChartsFixture.point(30, breakBefore: true),
            ChartsFixture.point(40), ChartsFixture.point(50, source: .watch),
            ChartsFixture.point(700)
        ]
        #expect(DayRoute.segments(of: points).map(\.count) == [1, 1, 2, 1, 1])
    }

    @Test("Lines skip single-point segments and carry the mean speed")
    func lines() {
        let lines = DayRoute.lines(of: ChartsFixture.steady + [ChartsFixture.point(5000)])
        #expect(lines.count == 1)
        #expect(abs((lines[0].meanSpeed ?? 0) - 10) < 0.01)
    }

    @Test("A segment is cut into stretches by speed, each with its own mean speed, joined end to end")
    func linesBySpeedStretch() throws {
        // 1 m/s walk for 60 s, then 30 m/s drive for 60 s, then 1 m/s again: one segment, three stretches.
        var points: [Point] = []
        var east = 0.0
        for second in stride(from: 0.0, through: 180, by: 10) {
            points.append(ChartsFixture.point(second, east: east))
            east += (60..<120).contains(second) ? 300 : 10
        }
        #expect(DayRoute.segments(of: points).count == 1)
        let lines = DayRoute.lines(of: points)
        #expect(lines.count == 3)
        let speeds = lines.compactMap(\.meanSpeed)
        #expect(speeds.count == 3)
        #expect(abs(speeds[0] - 1) < 0.05)
        #expect(abs(speeds[1] - 30) < 0.5)
        #expect(abs(speeds[2] - 1) < 0.05)
        #expect(lines[0].coordinates.last == lines[1].coordinates.first)
        #expect(lines[1].coordinates.last == lines[2].coordinates.first)
        #expect(lines.map(\.coordinates.count).reduce(0, +) == points.count + 2)
        #expect(TrackexRoute.speedColour(speeds[0]) != TrackexRoute.speedColour(speeds[1]))
    }

    @Test("A speed hovering on a colour edge does not cut the route into flickering pieces")
    func shortStretchesMerge() {
        // 10 s spacing: 2 m/s walk, then single 12 m/s edges alternating with 2 m/s, then a long walk.
        var points: [Point] = []
        var east = 0.0
        for (index, second) in stride(from: 0.0, through: 300, by: 10).enumerated() {
            points.append(ChartsFixture.point(second, east: east))
            east += (10..<20).contains(index) && index % 2 == 0 ? 120 : 20
        }
        let lines = DayRoute.lines(of: points)
        #expect(lines.count < 4)
        #expect(lines.map(\.coordinates.count).reduce(0, +) == points.count + lines.count - 1)
        #expect(lines.first?.coordinates.first == points.first?.coordinate)
        #expect(lines.last?.coordinates.last == points.last?.coordinate)
        for (a, b) in zip(lines, lines.dropFirst()) { #expect(a.coordinates.last == b.coordinates.first) }
    }

    @Test("A steady speed stays one line, and unknown speeds form their own stretch")
    func steadyStaysOneLine() {
        #expect(DayRoute.lines(of: ChartsFixture.steady).count == 1)
        let still = [ChartsFixture.point(0, speed: -1), ChartsFixture.point(0, east: 0, speed: -1)]
        #expect(DayRoute.stretches(of: still).count == 1)
        #expect(DayRoute.stretches(of: [ChartsFixture.point(0)]).isEmpty)
    }
}

@Suite("Charts speed chart")
struct ChartsSpeedChartTests {
    private let metric = Locale(identifier: "en_IE")
    private let british = Locale(identifier: "en_GB")

    @Test("Speed is plotted in km/h against hours since the first point")
    func values() throws {
        let model = try #require(SpeedChartModel.make(points: ChartsFixture.steady, locale: metric))
        let run = try #require(model.series.first?.runs.first)
        #expect(run.count == 11)
        #expect(abs(run[0].y - 36) < 0.001)
        #expect(run[0].x == 0)
        #expect(abs(run[10].x - 100.0 / 3600) < 1e-9)
        #expect(model.primaryDomain == 0...50)
        #expect(model.series.first?.role == .motion)
    }

    @Test("Unknown speeds and segment breaks split the line into runs")
    func runs() throws {
        let points = [
            ChartsFixture.point(0), ChartsFixture.point(10, east: 10), ChartsFixture.point(20, east: 20, speed: -1),
            ChartsFixture.point(30, east: 30), ChartsFixture.point(40, east: 40, breakBefore: true),
            ChartsFixture.point(50, east: 50)
        ]
        let model = try #require(SpeedChartModel.make(points: points, locale: metric))
        #expect(model.series[0].runs.map(\.count) == [2, 1, 2])
    }

    @Test("No known speed or no points gives no chart")
    func none() {
        #expect(SpeedChartModel.make(points: []) == nil)
        #expect(SpeedChartModel.make(points: [ChartsFixture.point(0, speed: -1)]) == nil)
    }

    @Test("A single point still has a usable domain")
    func single() throws {
        let model = try #require(SpeedChartModel.make(points: [ChartsFixture.point(0, speed: 0)]))
        #expect(model.xDomain.upperBound > model.xDomain.lowerBound)
        #expect(model.primaryDomain.upperBound >= 10)
    }

    @Test("An implausible stored speed is unknown: no spike on the axis, no maximum")
    func implausibleSpeed() throws {
        let points = [
            ChartsFixture.point(0, speed: 10), ChartsFixture.point(10, east: 100, speed: 4384.29),
            ChartsFixture.point(20, east: 200, speed: 10)
        ]
        #expect(DayStats(points: points).maxSpeed == 10)
        let model = try #require(SpeedChartModel.make(points: points, locale: metric))
        #expect(model.primaryDomain == 0...50)
        #expect(model.series[0].runs.map(\.count) == [1, 1])
    }

    @Test("A speed whose km/h and mph round to different ceilings labels each axis in its own unit")
    func axisCeilingFollowsTheUnit() throws {
        // 7 m/s is 25 km/h (ceiling 50) but 15.7 mph (ceiling 20): a metric ordinate under an mph label would show.
        let points = (0...10).map { ChartsFixture.point(Double($0) * 10, east: Double($0) * 70, speed: 7) }
        let metricChart = try #require(SpeedChartModel.make(points: points, locale: metric))
        let milesChart = try #require(SpeedChartModel.make(points: points, locale: british))
        #expect(metricChart.yLabels == ["0", "25", "50"])
        #expect(milesChart.yLabels == ["0", "10", "20"])
    }

    @Test("The axis is labelled in the locale's unit and in clock time at the point's own offset")
    func axisLabels() throws {
        let model = try #require(SpeedChartModel.make(points: ChartsFixture.steady, locale: metric))
        #expect(model.yLabels == ["0", "25", "50"])
        #expect(model.gridLineCount == 3)
        // The route lasts 100 s, so the start and the middle read the same minute and the middle is dropped.
        #expect(model.xLabels.count == 2)
        #expect(model.xLabels[0].position == 0)
        let zoned = Point(
            timestamp: Date(timeIntervalSince1970: 0), utcOffsetMinutes: 60, latitude: 51, longitude: 0,
            altitude: nil, horizontalAccuracy: 5, speed: 5, course: -1, source: .phone)
        let sameClock = DayFormat.clock(Date(timeIntervalSince1970: 0), offsetMinutes: 60, locale: metric)
        var next = zoned
        next.timestamp = zoned.timestamp.addingTimeInterval(60)
        let chart = try #require(SpeedChartModel.make(points: [zoned, next], locale: metric))
        #expect(chart.xLabels[0].text == sameClock)
        #expect(sameClock.contains("1:00") || sameClock.contains("01:00"))
        let miles = try #require(SpeedChartModel.make(points: ChartsFixture.steady, locale: british))
        #expect(miles.yLabels == ["0", "25", "50"])
        #expect(miles.accessibilitySummary.contains("miles per hour"))
        #expect(model.accessibilitySummary.contains("kilometres per hour"))
    }

    @Test("Scrubbing reads the nearest sample as a time and a speed, and nothing far from any sample")
    func scrubReadout() throws {
        let model = try #require(SpeedChartModel.make(points: ChartsFixture.steady, locale: metric))
        let readout = try #require(model.readout)
        let text = try #require(readout(50.0 / 3600))
        #expect(text.hasSuffix("36 km/h"))
        let far = [ChartsFixture.point(0), ChartsFixture.point(10, east: 50), ChartsFixture.point(7200, east: 51)]
        let sparse = try #require(SpeedChartModel.make(points: far, locale: metric))
        let sparseReadout = try #require(sparse.readout)
        #expect(sparseReadout(1) == nil)
    }

    @Test("A day that crosses a clock change labels each end and reads each sample in its own UTC offset")
    func offsetsChangeDuringTheDay() throws {
        let points = (0...8).map { index -> Point in
            var point = ChartsFixture.point(Double(index) * 500, east: Double(index) * 20)
            point.utcOffsetMinutes = index < 4 ? 0 : 60
            return point
        }
        let model = try #require(SpeedChartModel.make(points: points, locale: metric))
        let end = ChartsFixture.start.addingTimeInterval(4000)
        #expect(model.xLabels.first?.text == DayFormat.clock(ChartsFixture.start, offsetMinutes: 0, locale: metric))
        #expect(model.xLabels.count == 3)
        #expect(model.xLabels.last?.text == DayFormat.clock(end, offsetMinutes: 60, locale: metric))
        #expect(model.xLabels.last?.text != DayFormat.clock(end, offsetMinutes: 0, locale: metric))
        let readout = try #require(model.readout)
        let late = try #require(readout(4000.0 / 3600))
        #expect(late.hasPrefix(DayFormat.clock(end, offsetMinutes: 60, locale: metric)))
        let early = try #require(readout(0))
        #expect(early.hasPrefix(DayFormat.clock(ChartsFixture.start, offsetMinutes: 0, locale: metric)))
    }

    @Test("At an autumn clock change the same wall-clock time is told apart in the readout and kept as an end label")
    func repeatedWallClockAfterTheClocksGoBack() throws {
        // One hour after the start the clocks go back an hour: the end reads the same time on the clock as the start.
        let points = (0...6).map { index -> Point in
            var point = ChartsFixture.point(Double(index) * 600, east: Double(index) * 20)
            point.utcOffsetMinutes = index < 6 ? 60 : 0
            return point
        }
        let model = try #require(SpeedChartModel.make(points: points, locale: metric))
        let first = try #require(model.xLabels.first), last = try #require(model.xLabels.last)
        #expect(first.text == last.text, "the same wall-clock time at both ends")
        #expect(model.xLabels.count >= 2 && last.position > first.position, "the end label is not dropped as a repeat")
        let readout = try #require(model.readout)
        let early = try #require(readout(0)), late = try #require(readout(3600.0 / 3600))
        #expect(early != late, "the two readings of one wall-clock time differ: \(early) | \(late)")
        #expect(early.contains("UTC+1") && late.contains("UTC"), "\(early) | \(late)")
    }

    @Test("Inside a break between two drawn runs a scrub reads nothing; on a line, to its very end, it reads a sample (#305)")
    func noReadingInsideAGap() throws {
        let first = (0...10).map { ChartsFixture.point(Double($0) * 10, east: Double($0) * 10) }
        let second = (0...10).map { ChartsFixture.point(1000 + Double($0) * 10, east: 500 + Double($0) * 10) }
        let model = try #require(SpeedChartModel.make(points: first + second, locale: metric))
        #expect(model.series[0].runs.count == 2)
        let readout = try #require(model.readout)
        #expect(readout(300.0 / 3600) == nil)
        #expect(readout(500.0 / 3600) == nil)
        #expect(readout(50.0 / 3600) != nil)
        #expect(readout(100.0 / 3600) != nil)
        // Just past the end of a run is already the gap: no reach beyond the drawn line.
        #expect(readout(105.0 / 3600) == nil)
        #expect(readout(1050.0 / 3600) != nil)
    }

    @Test("A domain of a minute or two never shows the same clock time twice")
    func shortDomainLabels() throws {
        let model = try #require(SpeedChartModel.make(
            points: [ChartsFixture.point(0), ChartsFixture.point(30, east: 30)], locale: metric))
        let texts = model.xLabels.map(\.text)
        #expect(Set(texts).count == texts.count)
        #expect(model.xLabels.first?.position == 0)
        #expect(model.xLabels.last?.position == model.xDomain.upperBound)
        let lone = try #require(SpeedChartModel.make(points: [ChartsFixture.point(0)], locale: metric))
        #expect(Set(lone.xLabels.map(\.text)).count == lone.xLabels.count)
    }

    @Test("Distances are spoken in words, in the locale's unit")
    func spokenDistance() {
        #expect(DayFormat.distanceSpoken(12_400, locale: metric) == "12.4 kilometres")
        #expect(DayFormat.distanceSpoken(1000, locale: metric) == "1.0 kilometre")
        #expect(DayFormat.distanceSpoken(250, locale: metric) == "250 metres")
        #expect(DayFormat.distanceSpoken(12_400, locale: british) == "7.7 miles")
        #expect(DayFormat.distanceSpoken(40, locale: british) == "44 yards")
        #expect(DayFormat.distanceSpoken(50, locale: Locale(identifier: "en_US")) == "164 feet")
    }

    @Test("Figures are formatted for the screen, in kilometres")
    func formats() {
        #expect(DayFormat.distance(850, locale: metric) == "850 m")
        #expect(DayFormat.distance(12_345, locale: metric) == "12.3 km")
        #expect(DayFormat.duration(5_400) == "1 h 30 min")
        #expect(DayFormat.duration(120) == "2 min")
        #expect(DayFormat.speed(10, locale: metric) == "36 km/h")
        #expect(DayFormat.speed(nil, locale: metric) == "-")
        #expect(DayFormat.speedSpoken(nil, locale: metric) == "not available")
        #expect(DayFormat.speedSpoken(10, locale: metric) == "36 kilometres per hour")
    }

    /// B9: an empty total keeps the locale's road unit; "0 yd" and "0 ft" read as a different scale.
    @Test("An empty total reads in miles in a miles locale")
    func zeroDistance() {
        let american = Locale(identifier: "en_US")
        #expect(DayFormat.distance(0, locale: british) == "0 mi")
        #expect(DayFormat.distance(0, locale: american) == "0 mi")
        #expect(DayFormat.distanceSpoken(0, locale: british) == "0 miles")
        #expect(DayFormat.distance(0, locale: metric) == "0 m")
        #expect(DayFormat.distance(50, locale: british) == "55 yd")
    }

    @Test("Miles locales get miles and mph, with the map legend's rule")
    func milesLocales() {
        let american = Locale(identifier: "en_US")
        #expect(DayFormat.distance(16_093.44, locale: british) == "10.0 mi")
        #expect(DayFormat.distance(50, locale: british) == "55 yd")
        #expect(DayFormat.distance(50, locale: american) == "164 ft")
        #expect(DayFormat.speed(10, locale: british) == "22 mph")
        #expect(DayFormat.speedUnit(locale: british) == "mph")
        #expect(DayFormat.speedUnit(locale: metric) == "km/h")
        for identifier in ["en_GB", "en_US", "en_IE", "de_DE", "fr_FR", "ja_JP"] {
            let locale = Locale(identifier: identifier)
            #expect(DayFormat.usesMiles(locale) == (SpeedBandScale.edgeLabels(locale: locale).first == "4"), "\(identifier)")
        }
    }
}
