import Foundation
import Testing
@testable import TrackexCore

private func point(
    _ seconds: Int, east: Double, speed: Double = 1, source: PointSource = .phone, event: PointEvent? = nil,
    breakBefore: Bool = false
) -> Point {
    var point = Point(timestamp: Date(epochMilliseconds: 1_800_000_000_000 + Int64(seconds) * 1000), utcOffsetMinutes: 0,
                      latitude: 50, longitude: 10 + east / (111_195 * cos(50 * .pi / 180)),
                      altitude: nil, horizontalAccuracy: 5, speed: speed, course: -1, source: source, event: event)
    point.breakBefore = breakBefore
    return point
}

private struct Figures {
    let distance: Double
    let duration: Double
    let maxSpeed: Double?
    let edges: Int
}

/// The figures from their definition, sharing no traversal with `RouteSegments` or `DayStats`.
private func control(_ points: [Point]) -> Figures {
    let ordered = points.sorted { $0.timestamp < $1.timestamp }
    var distance = 0.0, duration = 0.0, edges = 0
    for (a, b) in zip(ordered, ordered.dropFirst()) {
        let seconds = Double(b.timestamp.epochMilliseconds - a.timestamp.epochMilliseconds) / 1000
        guard a.event == nil, b.event == nil, !b.breakBefore, seconds <= 600, a.source == b.source else { continue }
        let metres = Geo.haversine(a.coordinate, b.coordinate)
        guard metres <= 340 * max(seconds, 1) else { continue }
        distance += metres
        duration += b.timestamp.timeIntervalSince(a.timestamp)
        edges += 1
    }
    let speeds = ordered.filter { $0.event == nil }.map(\.speed).filter { $0 >= 0 && $0 <= 340 }
    return Figures(distance: distance, duration: duration, maxSpeed: speeds.max(), edges: edges)
}

private let joined = (0..<1000).map { point($0 * 10, east: Double($0) * 10, speed: Double($0 % 7)) }
private let broken = (0..<100).map { point($0 * 10, east: Double($0) * 10, breakBefore: true) }
/// Out of order, with a break, gaps of exactly and just over ten minutes, a source switch, a jump, visit points
/// and speeds that are unknown or implausible.
private let mixed: [Point] = [
    point(20, east: 20, speed: 3), point(0, east: 0, speed: -1), point(10, east: 10, speed: 400),
    point(30, east: 30, breakBefore: true), point(40, east: 40, speed: 340), point(640, east: 50),
    point(1241, east: 60), point(1250, east: 70, source: .watch), point(1260, east: 80, source: .watch),
    point(1270, east: 90_000, source: .watch), point(1280, east: 100, source: .watch),
    point(1290, east: 110, speed: 339, source: .watch, event: .arrived), point(1300, east: 120, source: .watch),
    point(1310, east: 130, source: .watch), point(1320, east: 140, source: .gpx), point(1330, east: 150, source: .gpx)
]

@Suite struct DayStatsEquivalenceTests {
    @Test(arguments: [joined, broken, mixed, [], [point(0, east: 0, speed: -1)], [point(0, east: 0, event: .left)]])
    func figuresEqualTheirDefinition(points: [Point]) {
        let expected = control(points)
        let stats = DayStats(points: points)
        #expect(stats.distanceMetres == expected.distance)
        #expect(stats.durationSeconds == expected.duration)
        #expect(stats.maxSpeed == expected.maxSpeed)
        #expect(stats.meanSpeed == (expected.duration > 0 ? expected.distance / expected.duration : nil))
        #expect(stats.pointCount == points.count)
    }

    /// One measurement for each pair that only its distance can still cut: 999 for 1,000 joined points, not 1,998.
    @Test func eachEdgeIsMeasuredOnce() {
        func measurements(_ points: [Point]) -> Int {
            var calls = 0
            _ = DayStats(points: points) {
                calls += 1
                return $0.distance(to: $1)
            }
            return calls
        }
        #expect(measurements(joined) == 999)
        #expect(measurements(broken) == 0)
        // The accepted edges and the two ends of the jump.
        #expect(measurements(mixed) == control(mixed).edges + 2)
    }
}
