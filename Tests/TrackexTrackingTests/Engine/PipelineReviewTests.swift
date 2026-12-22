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

    /// #259. Both the wall clock and fresh samples move back together. The delayed
    /// fix test below covers the opposite case where only a sample is older.
    @Test(arguments: [false, true])
    func freshMovementFollowingAClockRollback(restoringStay: Bool) throws {
        var pipeline = TrackingPipeline()
        let first = pipeline.handle(Fix.event(at: 3600, north: 0), now: Fix.time(3600))
        try #require(first.points.count == 1)
        if restoringStay {
            _ = pipeline.handle(.stationary(true), now: Fix.time(3610))
            let stay = try #require(pipeline.stay)
            pipeline = TrackingPipeline(stay: stay)
        }
        let points = (1...5).flatMap { index in
            let seconds = Double(index * 60)
            return pipeline.handle(Fix.event(at: seconds, north: seconds * 2, speed: 2), now: Fix.time(seconds)).points
        }
        withKnownIssue("Trackex #259 loses fresh movement until the wall clock catches up") {
            #expect(points.contains { $0.event == nil })
        }
    }

    @Test func aDelayedFixCannotMoveTheNextArrival() {
        let recent = Fix.sample(at: 10, north: 0)
        let (steps, _) = run([
            (10, .sample(recent)),
            (11, Fix.event(at: 5, north: 200)),
            (12, .stationary(true))
        ])
        let points = steps.flatMap(\.points)
        #expect(points.map(\.event) == [nil, .arrived])
        #expect(points.last?.latitude == recent.latitude)
    }

    @Test func aFixMillisecondsAfterItsReferenceGetsNoDerivedSpeed() {
        let (steps, _) = run([
            (0, Fix.event(at: 0, north: 0)),                         // kept
            (100, Fix.event(at: 100, north: 20)),                    // too close to be kept, still a reference
            (100.006, Fix.event(at: 100.006, north: 45, speed: -1))  // 25 m in 6 ms would be 4,000 m/s
        ])
        #expect(steps.flatMap(\.points).map(\.timestamp) == [Fix.time(0)])
    }

    @Test(arguments: [(104.9, false), (105.0, true)])
    func aDerivedSpeedNeedsAReferenceAtLeastFiveSecondsBack(seconds: Double, emitted: Bool) {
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
            (100, Fix.event(at: 100, north: 20)),                           // too close to be kept, a reference
            (105, Fix.event(at: 105, north: 20 + north, speed: -1))         // 60 m/s or 80 m/s
        ])
        let points = steps.flatMap(\.points)
        #expect(points.count == (emitted ? 2 : 1))
        if emitted { #expect(abs(points[1].speed - 60) < 1e-6) }
    }

    @Test func aMislocatedFixAfterAWalkIsNotASprint() {
        // A walker at 1.5 m/s, then a fix 85 m off with a 10 m accuracy five seconds on: 17 m/s.
        let (steps, _) = run([
            (0, Fix.event(at: 0, north: 0, accuracy: 10, speed: 1.5)),
            (20, Fix.event(at: 20, north: 30, accuracy: 10, speed: 1.5)),
            (25, Fix.event(at: 25, north: 115, accuracy: 10, speed: -1))
        ])
        #expect(steps.flatMap(\.points).map(\.timestamp) == [0, 20].map(Fix.time))
    }

    @Test func aFastRideKeepsItsDerivedSpeed() {
        // 20 m/s from 18 m/s: within three times the previous speed, so it is kept.
        let (steps, _) = run([
            (0, Fix.event(at: 0, north: 0, speed: 18)),
            (5, Fix.event(at: 5, north: 90, speed: 18)),
            (10, Fix.event(at: 10, north: 190, speed: -1))
        ])
        let points = steps.flatMap(\.points)
        #expect(points.count == 3)
        #expect(abs(points[2].speed - 20) < 1e-6)
    }

    @Test func fixesAtOneHertzWithPoorAccuracyStillGetASpeedAfterAMinute() {
        // 1.4 m/s with 30 m accuracy: a reference must be 60 m away, which takes 43 s of travel, more
        // than the 32 fixes the history once held.
        var script: [(TimeInterval, LocationEvent)] = [(0, Fix.event(at: 0, north: 0, accuracy: 30, speed: 1.4))]
        for second in 1...50 {
            let t = TimeInterval(second)
            script.append((t, Fix.event(at: t, north: 1.4 * t, accuracy: 30, speed: -1)))
        }
        let points = run(script).steps.flatMap(\.points)
        #expect(points.count > 1)
        #expect(abs((points.last?.speed ?? 0) - 1.4) < 0.01)
    }

    @Test func aRunOfSubsecondFixesStillGetsADerivedSpeed() {
        // 3 m/s with a fix every 0.4 s and no speed from Core Location: the interval for thinning runs from
        // the last fix kept, so a reference at least five seconds back exists once the run is long enough.
        var script: [(TimeInterval, LocationEvent)] = []
        for step in 0...40 {
            let t = 0.4 * TimeInterval(step)
            script.append((t, Fix.event(at: t, north: 3 * t, speed: -1)))
        }
        let points = run(script).steps.flatMap(\.points)
        #expect(!points.isEmpty)
        #expect(abs((points.last?.speed ?? 0) - 3) < 0.05)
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

    @Test func aDelayedFixFromBeforeAStayCannotCloseIt() {
        let (steps, pipeline) = run([
            (10, .visit(.arrived, Fix.sample(at: 10, north: 0))),
            (11, Fix.event(at: 5, north: 200))
        ])
        #expect(steps.flatMap(\.points).map(\.event) == [.arrived])
        #expect(pipeline.stay?.arrivedAt == Fix.time(10))
        #expect(earlyCloses(steps).isEmpty)
    }

    @Test func aDelayedInsideFixFromBeforeAStayCannotCloseItOrStartSleep() {
        var pipeline = TrackingPipeline()
        let zones = ZoneSet(circles: [Fix.zone(north: 200, radius: 50)])
        let arrival = Fix.sample(at: 10, north: 0)
        _ = pipeline.handle(.visit(.arrived, arrival), now: Fix.time(10), zones: zones)

        let delayed = pipeline.handle(Fix.event(at: 5, north: 200), now: Fix.time(11), zones: zones)
        #expect(delayed.points.isEmpty)
        #expect(delayed.sleepZones.isEmpty)
        #expect(pipeline.stay?.arrivedAt == Fix.time(10))

        let current = pipeline.handle(Fix.event(at: 12, north: 200), now: Fix.time(12), zones: zones)
        #expect(current.points.map(\.event) == [.left, nil])
        #expect(current.sleepZones == zones.circles)
    }

    @Test func anEqualTimeSightingStillAnchorsTheDeparture() {
        let (steps, _) = run([
            (10, .visit(.arrived, Fix.sample(at: 10, north: 0))),
            (11, Fix.event(at: 10, north: 0)),
            (1000, Fix.event(at: 1000, north: 200, speed: -1))
        ])
        let departure = steps.flatMap(\.points).last
        #expect(departure?.event == .left)
        #expect((departure?.timestamp ?? .distantFuture) < Fix.time(11))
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

    /// The zone covers 150 m to 250 m north. A visit whose true place may lie inside it opens no stay.
    @Test(arguments: [
        (0.0, 100.0, false),   // clear of the zone, but too coarse to place anything
        (120.0, 40.0, false),  // 30 m outside the rim, accurate to 40 m
        (200.0, 5.0, false),
        (100.0, 40.0, true)
    ])
    func aVisitArrivalOpensAStayOnlyClearOfEveryZone(north: Double, accuracy: Double, opens: Bool) {
        var pipeline = TrackingPipeline()
        let step = pipeline.handle(
            .visit(.arrived, Fix.sample(at: 10, north: north, accuracy: accuracy)), now: Fix.time(10),
            zones: ZoneSet(circles: [Fix.zone(north: 200, radius: 50)]))
        #expect(step.points.map(\.event) == (opens ? [.arrived] : []))
        #expect((pipeline.stay != nil) == opens)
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
