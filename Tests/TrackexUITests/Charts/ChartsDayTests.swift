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

    @Test("Segments split at break, arrived, gap and source switch")
    func segmentRules() {
        let points = [
            ChartsFixture.point(0), ChartsFixture.point(10, event: .arrived),
            ChartsFixture.point(20), ChartsFixture.point(30, breakBefore: true),
            ChartsFixture.point(40), ChartsFixture.point(50, source: .watch),
            ChartsFixture.point(700)
        ]
        #expect(DayRoute.segments(of: points).map(\.count) == [2, 1, 2, 1, 1])
    }

    @Test("Lines skip single-point segments and carry the mean speed")
    func lines() {
        let lines = DayRoute.lines(of: ChartsFixture.steady + [ChartsFixture.point(5000)])
        #expect(lines.count == 1)
        #expect(abs((lines[0].meanSpeed ?? 0) - 10) < 0.01)
    }
}

@Suite("Charts route projection")
struct ChartsProjectionTests {
    @Test("A route fits inside the rectangle and north is up")
    func fits() throws {
        let coordinates = ChartsFixture.steady.map(\.coordinate)
        let size = CGSize(width: 300, height: 200)
        let projection = try #require(DayRouteProjection(fitting: coordinates, in: size))
        let points = coordinates.map(projection.point(for:))
        #expect(points.allSatisfy { $0.x >= 0 && $0.x <= 300 && $0.y >= 0 && $0.y <= 200 })
        #expect(points.first!.x < points.last!.x)
        let north = projection.point(for: Coordinate(latitude: 51.001, longitude: 0))
        let south = projection.point(for: Coordinate(latitude: 51, longitude: 0))
        #expect(north.y < south.y)
    }

    @Test("A single place and an empty route do not divide by zero")
    func degenerate() throws {
        let one = Coordinate(latitude: 51, longitude: 0)
        let projection = try #require(DayRouteProjection(fitting: [one], in: CGSize(width: 100, height: 100)))
        let p = projection.point(for: one)
        #expect(p.x.isFinite && p.y.isFinite)
        #expect(projection.unitsPerMetre(at: one) > 0)
        #expect(DayRouteProjection(fitting: [], in: CGSize(width: 100, height: 100)) == nil)
        #expect(DayRouteProjection(fitting: [one], in: .zero) == nil)
    }
}

@Suite("Charts speed chart")
struct ChartsSpeedChartTests {
    @Test("Speed is plotted in km/h against hours since the first point")
    func values() throws {
        let model = try #require(SpeedChartModel.make(points: ChartsFixture.steady))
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
        let model = try #require(SpeedChartModel.make(points: points))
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

    @Test("Figures are formatted for the screen")
    func formats() {
        #expect(DayFormat.distance(850) == "850 m")
        #expect(DayFormat.distance(12_345) == "12.3 km")
        #expect(DayFormat.duration(5_400) == "1 h 30 min")
        #expect(DayFormat.duration(120) == "2 min")
        #expect(DayFormat.speed(10) == "36 km/h")
        #expect(DayFormat.speed(nil) == "-")
    }
}
