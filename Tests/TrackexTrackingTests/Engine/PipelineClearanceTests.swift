import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// The pipeline records no position whose accuracy reaches into a zone (#164). The zone covers 150 m to 250 m
/// north, so a fix at 120 m is 30 m outside it.
@Suite struct PipelineClearanceTests {
    private let zones = ZoneSet(circles: [Fix.zone(north: 200, radius: 50)])

    private struct Path {
        var name: String
        var events: [LocationEvent]
        var outputs: [PointEvent?]
    }

    private func run(_ events: [LocationEvent], pipeline: inout TrackingPipeline, zones: ZoneSet) -> [TrackingStep] {
        events.map { pipeline.handle($0, now: Fix.start, zones: zones) }
    }

    @Test(arguments: [(20.0, true), (30.0, true), (40.0, false)])
    func everyPositionOutputKeepsItsAccuracyClear(accuracy: Double, recorded: Bool) {
        let sample = Fix.sample(at: 10, north: 120, accuracy: accuracy)
        let paths = [
            Path(name: "moving", events: [.sample(sample)], outputs: [nil]),
            Path(name: "stationary after a fix", events: [.sample(sample), .stationary(true)], outputs: [nil, .arrived]),
            Path(name: "stationary before a fix", events: [.stationary(true), .sample(sample)], outputs: [.arrived]),
            Path(name: "visit", events: [.visit(.arrived, sample)], outputs: [.arrived])
        ]
        for path in paths {
            var pipeline = TrackingPipeline()
            let points = run(path.events, pipeline: &pipeline, zones: zones).flatMap(\.points)
            #expect(points.map(\.event) == (recorded ? path.outputs : []), "\(path.name)")
            #expect((pipeline.stay != nil) == (recorded && path.outputs.contains(.arrived)), "\(path.name)")
        }
    }

    @Test func anUncertainFixBreaksTheRouteAndIsNoEvidenceForSleep() {
        var pipeline = TrackingPipeline()
        let steps = run([
            Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 120, accuracy: 40), Fix.event(at: 20, north: 40)
        ], pipeline: &pipeline, zones: zones)
        #expect(steps.flatMap(\.points).map(\.timestamp) == [0, 20].map(Fix.time))
        #expect(steps.flatMap(\.points).map(\.breakBefore) == [false, true])
        #expect(steps[1].usableFix?.inside == true && steps[1].sleepZones.isEmpty)
    }

    @Test func aFixInsideStaysEvidenceAndTheWayOutNeedsNoSecondBreak() {
        var pipeline = TrackingPipeline()
        let steps = run([
            Fix.event(at: 0, north: 200), Fix.event(at: 10, north: 120, accuracy: 40), Fix.event(at: 20, north: 40)
        ], pipeline: &pipeline, zones: zones)
        #expect(steps[0].points.count == 1 && steps[0].sleepZones == zones.circles)
        #expect(steps[1].points.isEmpty && !pipeline.owesBreak)
        #expect(steps[2].points.map(\.breakBefore) == [false], "the filter owes the break after an inside fix")
    }

    @Test func anOverlappingZoneWithholdsAFixClearOfTheOther() {
        let both = ZoneSet(circles: zones.circles + [Fix.zone(north: 60, radius: 45)])
        var pipeline = TrackingPipeline()
        let step = pipeline.handle(Fix.event(at: 0, north: 120, accuracy: 20), now: Fix.start, zones: both)
        #expect(step.points.isEmpty)
    }

    @Test func aStayTheZonesNowWithholdIsForgottenWithoutAMarker() throws {
        var first = TrackingPipeline()
        _ = first.handle(.visit(.arrived, Fix.sample(at: 0, north: 120, accuracy: 20)), now: Fix.start)
        let stay: Stay = try #require(first.stay)
        var restored = TrackingPipeline(stay: stay)
        let wider = ZoneSet(circles: [Fix.zone(north: 200, radius: 65)])
        let step = restored.handle(.visit(.left, Fix.sample(at: 100, north: 0)), now: Fix.time(100), zones: wider)
        #expect(step.points.isEmpty && restored.stay == nil && restored.owesBreak)
    }

    @Test func aReplayGivesTheSameOutput() {
        let events = [Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 120, accuracy: 40), Fix.event(at: 20, north: 40)]
        var first = TrackingPipeline()
        var second = TrackingPipeline()
        let once = run(events, pipeline: &first, zones: zones).flatMap(\.points)
        #expect(once == run(events, pipeline: &second, zones: zones).flatMap(\.points))
        #expect(run(events, pipeline: &first, zones: zones).flatMap(\.points).isEmpty)
    }
}
