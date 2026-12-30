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

    @Test func aNewerVisitDepartureGivesOneDepartureAtItsTimeAndOffset() throws {
        var pipeline = seenStay()
        var sample = Fix.sample(at: 130, north: 0)
        sample.utcOffsetMinutes = 120
        var points: [Point] = []
        for event in [LocationEvent.visit(.left, Fix.sample(at: 60, north: 0)), .visit(.left, sample)] {
            points += pipeline.handle(event, now: Fix.time(131), zones: zones).points
        }
        #expect(points.map(\.event) == [.left])
        #expect(points.first?.timestamp == Fix.time(130))
        #expect(points.first?.utcOffsetMinutes == 120)
    }
}
