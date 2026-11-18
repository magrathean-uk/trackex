import Foundation
import Testing
@testable import TrackexCore

private func point(_ seconds: Double, _ source: PointSource, speed: Double = 1) -> Point {
    Point(timestamp: Date(epochMilliseconds: 1_800_000_000_000 + Int(seconds * 1000)), utcOffsetMinutes: 0,
          latitude: 50, longitude: 10, altitude: nil, horizontalAccuracy: 5, speed: speed, course: 0, source: source)
}

@Suite struct DisplayedPointsTests {
    @Test func watchPointsNearPhonePointsAreHidden() {
        let points = [point(0, .phone), point(10, .watch), point(20, .phone), point(500, .watch)]
        let shown = DisplayedPoints.displayed(points)
        #expect(shown.map(\.source) == [.phone, .phone, .watch])
        #expect(shown.last?.timestamp == points[3].timestamp)
    }

    @Test func windowIsInclusiveToTheMillisecondOnBothSides() {
        let phone = point(1000, .phone)
        #expect(DisplayedPoints.displayed([phone, point(1120, .watch)]).count == 1)
        #expect(DisplayedPoints.displayed([phone, point(880, .watch)]).count == 1)
        let justOutsideAfter = Point(timestamp: Date(epochMilliseconds: phone.timestamp.epochMilliseconds + 120_001),
                                     utcOffsetMinutes: 0, latitude: 50, longitude: 10, altitude: nil,
                                     horizontalAccuracy: 5, speed: 1, course: 0, source: .watch)
        #expect(DisplayedPoints.displayed([phone, justOutsideAfter]).count == 2)
        let justOutsideBefore = Point(timestamp: Date(epochMilliseconds: phone.timestamp.epochMilliseconds - 120_001),
                                      utcOffsetMinutes: 0, latitude: 50, longitude: 10, altitude: nil,
                                      horizontalAccuracy: 5, speed: 1, course: 0, source: .watch)
        #expect(DisplayedPoints.displayed([phone, justOutsideBefore]).count == 2)
    }

    @Test func equalPriorityNeverHidesAndGpxAndTimelineShareARank() {
        let same = [point(0, .gpx), point(5, .timeline), point(10, .phone), point(15, .phone)]
        let shown = DisplayedPoints.displayed(same)
        #expect(shown.map(\.source) == [.phone, .phone])
        let equal = [point(0, .gpx), point(5, .timeline), point(10, .gpx)]
        #expect(DisplayedPoints.displayed(equal).count == 3)
    }

    @Test func aHiddenPointStillHidesWorsePointsAsOnTheHub() {
        // The watch point at 100 s is hidden by the phone point, and still hides the health point
        // at 210 s (110 s away); the phone point is 210 s from it. The hub builds its time lists
        // from every point of the day, hidden or not.
        let points = [point(0, .phone), point(100, .watch), point(210, .health)]
        #expect(DisplayedPoints.displayed(points).map(\.source) == [.phone])
        let apart = [point(0, .phone), point(100, .watch), point(300, .health)]
        #expect(DisplayedPoints.displayed(apart).map(\.source) == [.phone, .health])
    }

    @Test func orderIsKeptAndEmptyIsEmpty() {
        let points = [point(30, .watch), point(10, .overland), point(20, .watch)]
        #expect(DisplayedPoints.displayed(points).map(\.timestamp) == points.map(\.timestamp))
        #expect(DisplayedPoints.displayed([]).isEmpty)
    }

    @Test func implausibleSpeedsAreUnknown() {
        #expect(DisplayedPoints.plausibleSpeed(of: point(0, .phone, speed: 12)) == 12)
        #expect(DisplayedPoints.plausibleSpeed(of: point(0, .phone, speed: 340)) == 340)
        #expect(DisplayedPoints.plausibleSpeed(of: point(0, .phone, speed: 340.5)) == nil)
        #expect(DisplayedPoints.plausibleSpeed(of: point(0, .phone, speed: 4384)) == nil)
        #expect(DisplayedPoints.plausibleSpeed(of: point(0, .phone, speed: -1)) == nil)
    }
}
