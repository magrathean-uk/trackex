import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

@Suite struct ZoneChangeTests {
    @Test(arguments: [(60, 0), (0, 60), (840, -600), (-600, 840), (345, 330)])
    func freshFixesKeepTheirOwnOffset(before: Int, after: Int) {
        var pipeline = TrackingPipeline()
        var first = Fix.sample(at: 0, north: 0)
        first.utcOffsetMinutes = before
        var next = Fix.sample(at: 120, north: 360)
        next.utcOffsetMinutes = after
        let points = [first, next].flatMap { pipeline.handle(.sample($0), now: $0.timestamp).points }
        #expect(points.map(\.timestamp) == [first.timestamp, next.timestamp])
        #expect(points.map(\.utcOffsetMinutes) == [before, after])
    }

    @Test(arguments: [(-120, 60), (120, 0)])
    func inferredDepartureAcrossRepeatedHour(seconds: Int, expected: Int) throws {
        var pipeline = TrackingPipeline()
        pipeline.deviceTimeZone = try #require(TimeZone(identifier: "Europe/London"))
        let transition = try Date("2026-10-25T01:00:00Z", strategy: .iso8601)
        var arrival = Fix.sample(at: 0, north: 0)
        arrival.timestamp = transition - 600
        _ = pipeline.handle(.visit(.arrived, arrival), now: arrival.timestamp)
        let departure = transition.addingTimeInterval(Double(seconds))
        pipeline.resume(at: departure)
        var next = Fix.sample(at: 0, north: 360)
        next.utcOffsetMinutes = 0
        next.timestamp = transition + 600
        let step = pipeline.handle(.sample(next), now: next.timestamp)
        let left = try #require(step.points.first)
        #expect(left.event == .left)
        #expect(left.timestamp == departure)
        #expect(left.utcOffsetMinutes == expected)
    }

    @Test func restoredVisitUsesDepartureOffset() throws {
        var pipeline = TrackingPipeline()
        let first = Fix.sample(at: 0, north: 0)
        _ = pipeline.handle(.visit(.arrived, first), now: first.timestamp)
        let stay = try #require(pipeline.stay)
        pipeline = TrackingPipeline(stay: stay)
        var next = Fix.sample(at: 120, north: 0)
        next.utcOffsetMinutes = 0
        let step = pipeline.handle(.visit(.left, next), now: next.timestamp)
        let left = try #require(step.points.first)
        #expect(left.event == .left)
        #expect(left.timestamp == next.timestamp)
        #expect(left.utcOffsetMinutes == next.utcOffsetMinutes)
    }
}
