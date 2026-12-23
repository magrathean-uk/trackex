import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// A visit whose arrival Core Location does not know must not open a stay in the year 1.
@Suite struct VisitTimeTests {
    private let now = Fix.time(1000)

    @Test func anUnknownArrivalCountsFromNowAndAKnownOneKeepsItsTime() {
        let open = VisitTimes.event(arrival: .distantPast, departure: .distantFuture, now: now)
        #expect(open.kind == .arrived)
        #expect(open.time == now)
        let known = VisitTimes.event(arrival: Fix.time(100), departure: .distantFuture, now: now)
        #expect(known.kind == .arrived)
        #expect(known.time == Fix.time(100))
        let left = VisitTimes.event(arrival: .distantPast, departure: Fix.time(900), now: now)
        #expect(left.kind == .left)
        #expect(left.time == Fix.time(900))
    }

    @Test func aFirstArrivalOlderThanAWeekOpensNoStay() {
        for age in [VisitTimes.maximumArrivalAge + 1, now.timeIntervalSince(.distantPast)] {
            var pipeline = TrackingPipeline()
            var visit = Fix.sample(at: 0, north: 0)
            visit.timestamp = now.addingTimeInterval(-age)
            #expect(pipeline.handle(.visit(.arrived, visit), now: now).points.isEmpty)
            #expect(pipeline.stay == nil)
        }
        // Two days at home before the app first ran is a real stay.
        var pipeline = TrackingPipeline()
        var visit = Fix.sample(at: 0, north: 0)
        visit.timestamp = now.addingTimeInterval(-2 * 86_400)
        #expect(pipeline.handle(.visit(.arrived, visit), now: now).points.map(\.event) == [.arrived])
    }
}
