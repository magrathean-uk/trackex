import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// A departure must be newer than the latest sighting within the stay radius (#187). The stay opens at 10 s and
/// is seen again at 100 s; the zone covers 150 m to 250 m north.
@Suite struct StayDepartureTests {
    private let zones = ZoneSet(circles: [Fix.zone(north: 200, radius: 50)])

    private func seenStay() -> TrackingPipeline {
        var pipeline = TrackingPipeline()
        _ = pipeline.handle(.visit(.arrived, Fix.sample(at: 10, north: 0)), now: Fix.time(10), zones: zones)
        _ = pipeline.handle(Fix.event(at: 100, north: 0), now: Fix.time(100), zones: zones)
        return pipeline
    }

    /// 140 m is beyond the stay radius and clear of the zone; 200 m is inside it.
    @Test(arguments: [(60.0, 140.0), (100.0, 140.0), (60.0, 200.0), (100.0, 200.0)])
    func aStaleDepartureFixChangesNothing(seconds: Double, north: Double) throws {
        var pipeline = seenStay()
        let stay = try #require(pipeline.stay)
        let step = pipeline.handle(Fix.event(at: seconds, north: north), now: Fix.time(101), zones: zones)
        #expect(step.points.isEmpty)
        #expect(step.sleepZones.isEmpty && step.usableFix == nil)
        #expect(pipeline.stay == stay)
    }

    @Test(arguments: [140.0, 200.0])
    func aNewerExitGivesOneDepartureNoEarlierThanTheLastSighting(north: Double) throws {
        var pipeline = seenStay()
        var points: [Point] = []
        for event in [Fix.event(at: 60, north: north), Fix.event(at: 100, north: north), Fix.event(at: 130, north: north)] {
            points += pipeline.handle(event, now: Fix.time(130), zones: zones).points
        }
        #expect(points.map(\.event) == [.left, nil])
        let departure = try #require(points.first)
        #expect(departure.timestamp >= Fix.time(100) && departure.timestamp < Fix.time(130))
        #expect(pipeline.stay == nil)
    }

    @Test func anOlderSightingDoesNotMoveTheLatestOneBack() {
        var pipeline = seenStay()
        _ = pipeline.handle(Fix.event(at: 60, north: 0), now: Fix.time(101), zones: zones)
        let stale = pipeline.handle(Fix.event(at: 80, north: 140), now: Fix.time(102), zones: zones)
        #expect(stale.points.isEmpty && pipeline.stay != nil)
    }
}
