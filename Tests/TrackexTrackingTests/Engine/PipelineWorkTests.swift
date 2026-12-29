import Foundation
import Synchronization
import Testing
@testable import TrackexCore
@testable import TrackexTracking

/// The pipeline derives no speed it will not use, and classifies an inside fix in one pass (#170).
@Suite struct PipelineWorkTests {
    /// Sixty fixes a second apart, moving north at 8 m/s with a known speed.
    private func moving(counting derivations: Calls) -> TrackingPipeline {
        var pipeline = TrackingPipeline()
        pipeline.onSpeedDerivation = { derivations.add() }
        for second in 0..<60 {
            let time = TimeInterval(second)
            _ = pipeline.handle(Fix.event(at: time, north: 8 * time, speed: 8), now: Fix.time(time))
        }
        return pipeline
    }

    /// The fix at 60 s is 480 m north and has no speed of its own.
    private func next(accuracy: Double = 10) -> LocationEvent {
        Fix.event(at: 60, north: 480, accuracy: accuracy, speed: -1)
    }

    @Test(arguments: [false, true])
    func aMovingOrInsideFixStillGetsItsDerivedSpeed(inside: Bool) throws {
        let derivations = Calls()
        var pipeline = moving(counting: derivations)
        let zones = ZoneSet(circles: inside ? [Fix.zone(north: 480, radius: 30)] : [])
        let step = pipeline.handle(next(), now: Fix.time(60), zones: zones)
        let point = try #require(step.points.last)
        #expect(point.timestamp == Fix.time(60))
        #expect(abs(point.speed - 8) < 1e-6)
        #expect(derivations.total == 1)
    }

    @Test func anUnusableFixDerivesNothing() {
        let derivations = Calls()
        var pipeline = moving(counting: derivations)
        #expect(pipeline.handle(next(accuracy: 80), now: Fix.time(60)).points.isEmpty)
        #expect(derivations.total == 0)
    }

    @Test func anUncertainFixDerivesNothing() {
        let derivations = Calls()
        var pipeline = moving(counting: derivations)
        let zones = ZoneSet(circles: [Fix.zone(north: 500, radius: 15)])     // 5 m clear, accurate to 10 m
        #expect(pipeline.handle(next(), now: Fix.time(60), zones: zones).points.isEmpty)
        #expect(derivations.total == 0 && pipeline.owesBreak)
    }

    @Test func aStationaryFixDerivesNothingAndStillPlacesTheMarker() {
        let derivations = Calls()
        var pipeline = TrackingPipeline()
        pipeline.onSpeedDerivation = { derivations.add() }
        _ = pipeline.handle(.stationary(true), now: Fix.start)
        #expect(pipeline.handle(next(), now: Fix.time(60)).points.map(\.event) == [.arrived])
        #expect(pipeline.handle(Fix.event(at: 70, north: 700, speed: -1), now: Fix.time(70)).points.isEmpty)
        #expect(derivations.total == 0)
    }

    /// Duplicates, overlaps, a miss, a rim and radii outside the range, in a fixed order.
    private var circles: [ZoneCircle] {
        let here = Fix.sample(at: 0, north: 0)
        let centre = Coordinate(latitude: here.latitude, longitude: here.longitude)
        let rim = ZoneGeometry.distance(from: Fix.zone(north: 100, radius: 1).centre, to: centre)
        return [
            Fix.zone(north: 20, radius: 50), Fix.zone(north: 900, radius: 50), Fix.zone(north: 20, radius: 50),
            Fix.zone(north: 100, radius: rim), Fix.zone(north: 8, radius: 1), Fix.zone(north: 100, radius: .infinity)
        ]
    }

    @Test func onePassMatchesTheMembershipOfEveryCircleInOrder() {
        let zones = ZoneSet(circles: circles)
        let coordinate = Fix.zone(north: 0, radius: 10).centre
        var calls = 0
        let containing = zones.members(containing: coordinate) {
            calls += 1
            return ZoneGeometry.distance(from: $0, to: $1)
        }
        #expect(calls == circles.count)
        #expect(containing == zones.circles.filter { ZoneSet(circles: [$0]).contains(coordinate) })
        #expect(containing == [0, 2, 4, 5].map { zones.circles[$0] }, "a rim is outside; 1 m is clamped to 10 m")
    }

    @Test func theSleepZonesFollowTheZonesOfEachFix() {
        var pipeline = TrackingPipeline()
        let zones = ZoneSet(circles: circles)
        let step = pipeline.handle(Fix.event(at: 0, north: 0), now: Fix.start, zones: zones)
        #expect(step.sleepZones == [0, 2, 4, 5].map { zones.circles[$0] })
        let edited = ZoneSet(circles: [Fix.zone(north: 900, radius: 50), Fix.zone(north: 0, radius: 20)])
        let after = pipeline.handle(Fix.event(at: 10, north: 0), now: Fix.time(10), zones: edited)
        #expect(after.sleepZones == [edited.circles[1]])
    }
}

private final class Calls: Sendable {
    private let count = Mutex(0)
    var total: Int { count.withLock { $0 } }
    func add() { count.withLock { $0 += 1 } }
}
