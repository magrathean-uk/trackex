import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// F2: a system clock set back while recording must not drop the fixes of the new timeline (synthetic fixes).
@Suite struct ClockRollbackTests {
    private let jump: TimeInterval = -900

    private func run(_ script: [(TimeInterval, LocationEvent)]) -> (steps: [TrackingStep], pipeline: TrackingPipeline) {
        var pipeline = TrackingPipeline()
        var steps: [TrackingStep] = []
        for (seconds, event) in script { steps.append(pipeline.handle(event, now: Fix.time(seconds))) }
        return (steps, pipeline)
    }

    @Test func fixesAfterABackwardsJumpAreStillEmittedInOrder() {
        let (steps, _) = run([
            (0, Fix.event(at: 0, north: 0)),
            (10, Fix.event(at: 10, north: 50)),
            (20, Fix.event(at: 20, north: 100)),
            // The wall clock is set back by 15 minutes: the next fixes are stamped far before the last output.
            (20, Fix.event(at: 20 + jump, north: 150)),
            (30, Fix.event(at: 30 + jump, north: 200)),
            (40, Fix.event(at: 40 + jump, north: 250))
        ])
        let stamps = steps.flatMap(\.points).map(\.timestamp)
        #expect(stamps == [0, 10, 20, 20 + jump, 30 + jump, 40 + jump].map(Fix.time))
        let afterJump = Array(stamps.suffix(3))
        #expect(afterJump == afterJump.sorted())
        #expect(Set(afterJump).count == 3)
    }

    @Test func aSmallLateFixIsNotABackwardsJump() {
        let (steps, _) = run([
            (0, Fix.event(at: 0, north: 0)),
            (10, Fix.event(at: 10, north: 50)),
            (11, Fix.event(at: 6, north: 80)),   // 4 s late: dropped, as before
            (20, Fix.event(at: 20, north: 100))
        ])
        #expect(steps.flatMap(\.points).map(\.timestamp) == [0, 10, 20].map(Fix.time))
    }

    @Test func aBackwardsJumpWithAnOpenStayClosesItAndStartsANewStay() {
        let (steps, pipeline) = run([
            (0, Fix.event(at: 0, north: 0)),
            (10, Fix.event(at: 10, north: 50)),
            (11, .stationary(true)),                              // arrived at 10
            (20, Fix.event(at: 20, north: 50)),                   // seen inside the stay
            (20, Fix.event(at: 20 + jump, north: 50)),            // the clock goes back while still
            (30, Fix.event(at: 30 + jump, north: 50))
        ])
        let points = steps.flatMap(\.points)
        #expect(points.map(\.event) == [nil, nil, .arrived, .left, .arrived])
        // The old stay ends at its last sighting; the new one starts on the new timeline.
        #expect(points[3].timestamp == Fix.time(20))
        #expect(points[4].timestamp == Fix.time(20 + jump))
        #expect(pipeline.stay?.arrivedAt == Fix.time(20 + jump))
    }

    @Test func aBackwardsJumpWhileMovingFromAnOpenStayClosesItAndEmitsTheFix() {
        let (steps, pipeline) = run([
            (0, Fix.event(at: 0, north: 0)),
            (10, Fix.event(at: 10, north: 50)),
            (11, .stationary(true)),
            (15, .stationary(false)),
            (20, Fix.event(at: 20, north: 52)),
            (20, Fix.event(at: 20 + jump, north: 52)),
            (30, Fix.event(at: 30 + jump, north: 100))
        ])
        let points = steps.flatMap(\.points)
        #expect(points.map(\.event) == [nil, nil, .arrived, .left, nil, nil])
        #expect(points.suffix(2).map(\.timestamp) == [20 + jump, 30 + jump].map(Fix.time))
        #expect(pipeline.stay == nil)
    }
}
