import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// Derived-speed guards (TRK-1) and the early-close trace (FLD-7), over synthetic fixes.
@Suite struct PipelineReviewTests {
    /// Runs a pipeline over `(now, event)` pairs; `now` is the event's own second.
    private func run(_ script: [(TimeInterval, LocationEvent)]) -> (steps: [TrackingStep], pipeline: TrackingPipeline) {
        var pipeline = TrackingPipeline()
        var steps: [TrackingStep] = []
        for (seconds, event) in script { steps.append(pipeline.handle(event, now: Fix.time(seconds))) }
        return (steps, pipeline)
    }

    private func earlyCloses(_ steps: [TrackingStep]) -> [DiagnosticsEvent] {
        steps.flatMap(\.diagnostics).filter { $0.fields["state"] == .string("stay_closed_early") }
    }

    @Test func aFixMillisecondsAfterItsReferenceGetsNoDerivedSpeed() {
        let (steps, _) = run([
            (0, Fix.event(at: 0, north: 0)),                         // kept
            (100, Fix.event(at: 100, north: 20)),                    // too close to be kept, still a reference
            (100.006, Fix.event(at: 100.006, north: 45, speed: -1))  // 25 m in 6 ms would be 4,000 m/s
        ])
        #expect(steps.flatMap(\.points).map(\.timestamp) == [Fix.time(0)])
    }

    @Test(arguments: [(101.9, false), (102.0, true)])
    func aDerivedSpeedNeedsAReferenceAtLeastTwoSecondsBack(seconds: Double, emitted: Bool) {
        let (steps, _) = run([
            (0, Fix.event(at: 0, north: 0)),
            (100, Fix.event(at: 100, north: 20)),
            (seconds, Fix.event(at: seconds, north: 60, speed: -1))
        ])
        let points = steps.flatMap(\.points)
        #expect(points.count == (emitted ? 2 : 1))
        if emitted { #expect(abs(points[1].speed - 40 / (seconds - 100)) < 1e-6) }
    }

    @Test func movementWithinTheTwoAccuraciesGivesNoDerivedSpeed() {
        let (steps, _) = run([
            (0, Fix.event(at: 0, north: 0, accuracy: 20)),
            (10, Fix.event(at: 10, north: 30, accuracy: 20, speed: -1))     // 30 m, within 20 m plus 20 m
        ])
        #expect(steps.flatMap(\.points).map(\.timestamp) == [Fix.time(0)])
    }

    @Test(arguments: [(300.0, true), (400.0, false)])
    func aDerivedSpeedAboveTheCeilingIsDropped(north: Double, emitted: Bool) {
        let (steps, _) = run([
            (0, Fix.event(at: 0, north: 0)),
            (5, Fix.event(at: 5, north: north, speed: -1))                  // 60 m/s or 80 m/s
        ])
        let points = steps.flatMap(\.points)
        #expect(points.count == (emitted ? 2 : 1))
        if emitted { #expect(abs(points[1].speed - 60) < 1e-6) }
    }

    @Test func slowWalkingStillGetsASpeedFromAnOlderFix() {
        // 1.4 m/s at one fix a second, all with an unknown speed but the first: the newest fixes are too
        // close to tell travel from noise, so the reference is the newest one far enough back.
        var script: [(TimeInterval, LocationEvent)] = [(0, Fix.event(at: 0, north: 0))]
        for second in 1...30 {
            let t = TimeInterval(second)
            script.append((t, Fix.event(at: t, north: 1.4 * t, speed: -1)))
        }
        let points = run(script).steps.flatMap(\.points)
        #expect(points.map(\.timestamp) == [0, 18].map(Fix.time))
        #expect(abs(points[1].speed - 1.4) < 0.01)
    }

    @Test func aFixAwayRightAfterAnArrivalCannotCloseTheStayWhileStationary() {
        let (steps, pipeline) = run([
            (0, Fix.event(at: 0, north: 0)),
            (10, Fix.event(at: 10, north: 40)),
            (11, .stationary(true)),
            (12, Fix.event(at: 12, north: 200))
        ])
        #expect(steps.flatMap(\.points).map(\.event) == [nil, nil, .arrived])
        #expect(pipeline.stay != nil)
        #expect(earlyCloses(steps).isEmpty)
    }

    @Test func aStayClosedWithinAMinuteOfOpeningIsLogged() throws {
        let (steps, pipeline) = run([
            (0, Fix.event(at: 0, north: 0)),
            (10, Fix.event(at: 10, north: 40)),
            (11, .stationary(true)),
            (12, .stationary(false)),
            (20, Fix.event(at: 20, north: 200))
        ])
        #expect(pipeline.stay == nil)
        let line = try #require(earlyCloses(steps).first)
        #expect(earlyCloses(steps).count == 1)
        #expect(line.fields["cause"] == .string("fix"))
        #expect(line.fields["stay_age_s"] == .double(9))
        #expect(line.fields["distance_m"] == .double(160))
        #expect(line.fields["speed_known"] == .bool(true))
    }

    @Test func aStayThatLastedIsNotLoggedWhenItCloses() {
        let (steps, _) = run([
            (0, Fix.event(at: 0, north: 0)),
            (10, Fix.event(at: 10, north: 40)),
            (11, .stationary(true)),
            (12, .stationary(false)),
            (100, Fix.event(at: 100, north: 200))
        ])
        #expect(earlyCloses(steps).isEmpty)
    }

    @Test func aVisitDepartureSoonAfterItsArrivalIsLogged() throws {
        let (steps, _) = run([
            (0, Fix.event(at: 0, north: 0)),
            (5, .visit(.arrived, Fix.sample(at: 5, north: 3))),
            (30, .visit(.left, Fix.sample(at: 30, north: 3)))
        ])
        let line = try #require(earlyCloses(steps).first)
        #expect(line.fields["cause"] == .string("visit"))
        #expect(line.fields["stay_age_s"] == .double(25))
    }
}
