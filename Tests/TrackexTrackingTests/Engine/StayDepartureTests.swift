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

    @Test(arguments: [60.0, 100.0])
    func aStaleVisitDepartureChangesNothing(seconds: Double) throws {
        var pipeline = seenStay()
        let stay = try #require(pipeline.stay)
        let visit = LocationEvent.visit(.left, Fix.sample(at: seconds, north: 0))
        #expect(pipeline.handle(visit, now: Fix.time(101), zones: zones).points.isEmpty)
        #expect(pipeline.stay == stay)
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

    /// The clocks go back after the last sighting and before the newer fix: the departure is dated at the sighting
    /// and takes the offset in force then, after delayed evidence of both kinds.
    @Test func aDepartureAcrossAClockChangeTakesTheOffsetAtItsOwnTime() throws {
        let change = Date(timeIntervalSince1970: 1_792_890_000)
        func sample(_ seconds: TimeInterval, offset: Int, north: Double = 0) -> LocationSample {
            var sample = Fix.sample(at: 0, north: north)
            sample.timestamp = change.addingTimeInterval(seconds)
            sample.utcOffsetMinutes = offset
            return sample
        }
        var pipeline = TrackingPipeline()
        pipeline.deviceTimeZone = try #require(TimeZone(identifier: "Europe/London"))
        _ = pipeline.handle(.visit(.arrived, sample(-100, offset: 60)), now: change.addingTimeInterval(-100))
        _ = pipeline.handle(.sample(sample(-50, offset: 60)), now: change.addingTimeInterval(-50))
        let events: [LocationEvent] = [
            .visit(.left, sample(-80, offset: 60)), .sample(sample(-80, offset: 60, north: 140)),
            .sample(sample(30, offset: 0, north: 140))
        ]
        let points = events.flatMap { pipeline.handle($0, now: change.addingTimeInterval(30)).points }
        #expect(points.map(\.event) == [.left, nil])
        #expect(points.first?.timestamp == change.addingTimeInterval(-50))
        #expect(points.map(\.utcOffsetMinutes) == [60, 0])
    }

    @Test func anOlderSightingDoesNotMoveTheLatestOneBack() {
        var pipeline = seenStay()
        _ = pipeline.handle(Fix.event(at: 60, north: 0), now: Fix.time(101), zones: zones)
        let stale = pipeline.handle(Fix.event(at: 80, north: 140), now: Fix.time(102), zones: zones)
        #expect(stale.points.isEmpty && pipeline.stay != nil)
    }
}
