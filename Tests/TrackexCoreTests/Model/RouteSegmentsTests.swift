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

    /// A walk east whose third fix lies 50 km to the north: it joins neither side, so it adds nothing.
    @Test func oneStrayFixAddsNoLineAndNoDistance() {
        let walk = (0..<6).map { point(Double($0) * 10, east: Double($0) * 10, north: $0 == 2 ? 50_000 : 0) }
        #expect(RouteSegments.split(walk).map(\.count) == [2, 1, 3])
        let stats = DayStats(points: walk)
        #expect(abs(stats.distanceMetres - 30) < 0.5, "\(stats.distanceMetres)")
        #expect(stats.durationSeconds == 30)
        #expect(stats.pointCount == 6, "the stray fix stays counted")
    }

    /// The same cases as the hub's `an_edge_ends_a_segment_only_above_the_plausible_speed`.
    @Test func anEdgeEndsASegmentOnlyAboveThePlausibleSpeed() {
        func joined(after seconds: Double, metres: Double) -> Bool {
            RouteSegments.split([point(0, east: 0), point(seconds, east: 0, north: metres)]).count == 1
        }
        // An aircraft's 300 m/s stays joined; the limit is 6,800 m in 20 s.
        #expect(joined(after: 20, metres: 6_000))
        #expect(joined(after: 20, metres: 6_790))
        #expect(!joined(after: 20, metres: 6_810))
        // Fixes less than a second apart, or at the same instant, are measured over one second.
        #expect(joined(after: 0, metres: 5))
        #expect(joined(after: 0.1, metres: 330))
        #expect(!joined(after: 0, metres: 350))
        #expect(!joined(after: 0.1, metres: 350))
    }

    @Test func aLoneVisitPointDrawsNothing() {
        #expect(RouteSegments.split([point(0, east: 0, event: .left)]).isEmpty)
    }

    /// `split` and `DayStats` share one traversal: its segments must still hold every point but the visit points,
    /// in time order, whatever order they came in.
    @Test func segmentsFromAShuffledDayKeepTimeOrder() {
        let shuffled = [day[5], day[2], day[4], day[0], day[6], day[3], day[1]]
        #expect(RouteSegments.split(shuffled) == [[day[0], day[1], day[2]], [day[5], day[6]]])
        #expect(RouteSegments.split([]).isEmpty)
    }
}
