import Foundation
import Testing
@testable import TrackexCore

private struct DayDetail: Decodable {
    var points: [Point]
}

private struct DayList: Decodable {
    var days: [DayFigures]
}

private struct DayFigures: Decodable {
    var distance: Double
    var duration: Int
    var maxSpeed: Double?
    var pointCount: Int

    enum CodingKeys: String, CodingKey {
        case distance = "distance_m", duration = "duration_s", maxSpeed = "max_speed_mps", pointCount = "point_count"
    }
}

private struct TrackList: Decodable {
    var features: [TrackFeature]
}

private struct TrackFeature: Decodable {
    var geometry: TrackGeometry
    var properties: TrackProperties
}

private struct TrackGeometry: Decodable {
    var coordinates: [[[Double]]]
}

private struct TrackProperties: Decodable {
    var lines: [LineProperties]
}

private struct LineProperties: Decodable {
    var source: PointSource
    var meanSpeed: Double?

    enum CodingKeys: String, CodingKey {
        case source, meanSpeed = "mean_speed_mps"
    }
}

/// The day rules against the shared fixtures in `fixtures/history`: the hub's tests require its replies to equal the
/// same files, so a day shows the same line and the same figures on the Days list (the hub's) and the Day screen
/// (computed here).
@Suite struct DayRulesFixtureTests {
    private func load<T: Decodable>(_ name: String) throws -> T {
        let url = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "fixtures/history/valid/\(name).json")
        return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
    }

    /// `floor(x * 10^places + 0.5) / 10^places`, the contract's rounding.
    private func rounded(_ value: Double, places: Int) -> Double {
        let scale = pow(10, Double(places))
        return (value * scale + 0.5).rounded(.down) / scale
    }

    @Test(arguments: ["zone-day", "rules-day"])
    func theFiguresAreTheHubs(_ day: String) throws {
        let detail: DayDetail = try load("day-detail--\(day)")
        let days: DayList = try load("days--\(day)")
        let hub = try #require(days.days.first)
        let stats = DayStats(points: DisplayedPoints.displayed(detail.points))
        #expect(abs(rounded(stats.distanceMetres, places: 1) - hub.distance) < 0.11, "\(stats.distanceMetres)")
        #expect(Int((stats.durationSeconds * 1000).rounded()) / 1000 == hub.duration)
        #expect(stats.maxSpeed.map { rounded($0, places: 2) } == hub.maxSpeed)
        #expect(detail.points.count == hub.pointCount)
    }

    @Test(arguments: ["zone-day", "rules-day"])
    func theLinesAreTheHubs(_ day: String) throws {
        let detail: DayDetail = try load("day-detail--\(day)")
        let tracks: TrackList = try load("tracks--\(day)-level0")
        let hub = try #require(tracks.features.first)
        let lines = RouteSegments.split(DisplayedPoints.displayed(detail.points)).filter { $0.count >= 2 }
        #expect(lines.map { $0[0].source } == hub.properties.lines.map(\.source))
        #expect(lines.map { ends(of: $0.map { [$0.longitude, $0.latitude] }) } == hub.geometry.coordinates.map(ends(of:)))
        for (line, properties) in zip(lines, hub.properties.lines) {
            let mean = try #require(DayStats(points: line).meanSpeed)
            #expect(abs(mean - (properties.meanSpeed ?? 0)) < 0.0051, "\(mean)")
        }
    }

    /// The first and last vertex of a line: simplification keeps both, so they place every split.
    private func ends(of line: [[Double]]) -> [[Double]] { [line[0], line[line.count - 1]] }
}
