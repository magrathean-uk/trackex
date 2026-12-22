import Foundation
import Testing
@testable import TrackexCore

private func point(_ seconds: Double, east: Double, north: Double = 0, event: PointEvent? = nil, speed: Double = 1) -> Point {
    Point(timestamp: Date(epochMilliseconds: 1_800_000_000_000 + Int64(seconds * 1000)), utcOffsetMinutes: 0,
          latitude: 50 + north / 111_195, longitude: 10 + east / (111_195 * cos(50 * .pi / 180)),
          altitude: nil, horizontalAccuracy: 5, speed: speed, course: -1, source: .phone, event: event)
}

@Suite struct RouteSegmentsTests {
    /// A walk east to 20 m, an `arrived` estimate 350 m north, a stay, a `left` estimate there, then on east.
    private let day = [
        point(0, east: 0), point(10, east: 10), point(20, east: 20),
        point(30, east: 20, north: 350, event: .arrived, speed: 99),
        point(300, east: 20, north: 350, event: .left, speed: 99),
        point(310, east: 30), point(320, east: 40)
    ]

    @Test func visitPointsEndSegmentsButAreNeverInOne() {
        let segments = RouteSegments.split(day)
        #expect(segments.map { $0.map(\.timestamp) } == [
            [day[0], day[1], day[2]].map(\.timestamp), [day[5], day[6]].map(\.timestamp)
        ])
        #expect(!segments.joined().contains { $0.event != nil })
    }

    @Test func visitPointsAddNoDistanceDurationOrSpeed() {
        let stats = DayStats(points: day)
        #expect(abs(stats.distanceMetres - 30) < 0.5, "no spike to the estimate: \(stats.distanceMetres)")
        #expect(stats.durationSeconds == 30)
        #expect(stats.maxSpeed == 1)
        #expect(stats.pointCount == day.count)
    }

    /// Exactly ten minutes apart is not "more than" ten minutes, whatever the fraction of the second: the gap is
    /// measured in whole milliseconds, not in the difference of two floating-point dates.
    @Test func aGapOfExactlyTheLimitDoesNotSplitAndOneMillisecondMoreDoes() {
        let limit = Int64(Contract.segmentGapSeconds * 1000)
        for step in 0..<2000 {
            let start = 1_781_420_400_000 + Int64(step) * 7_919 + 123
            let first = Point(timestamp: Date(epochMilliseconds: start), utcOffsetMinutes: 0, latitude: 50, longitude: 10,
                              altitude: nil, horizontalAccuracy: 5, speed: 1, course: -1, source: .phone)
            var exact = first
            exact.timestamp = Date(epochMilliseconds: start + limit)
            var over = first
            over.timestamp = Date(epochMilliseconds: start + limit + 1)
            #expect(RouteSegments.split([first, exact]).count == 1, "start \(start)")
            #expect(RouteSegments.split([first, over]).count == 2, "start \(start)")
        }
    }

    @Test func aLoneVisitPointDrawsNothing() {
        #expect(RouteSegments.split([point(0, east: 0, event: .left)]).isEmpty)
    }
}
