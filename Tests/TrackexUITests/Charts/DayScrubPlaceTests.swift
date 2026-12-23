#if os(iOS) || os(macOS)
import Foundation
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

/// The place of the moment read on the speed chart: where the route is drawn, never where the map hides it.
@MainActor
@Suite("Day scrub place")
struct DayScrubPlaceTests {
    /// 100 s at 10 m/s east; the stub history's one zone has a radius of 50 m around the first point.
    private func loaded(_ points: [Point] = ChartsFixture.steady, purged: [PurgedArea] = []) async -> DayModel {
        let history = ChartsHistory(points: points)
        await history.purgeWhileReadingDay(purged)
        let model = DayModel(day: LocalDay("2026-11-13")!, history: history, deletions: ChartsDeletions(script: []))
        await model.load()
        return model
    }

    private func hours(_ seconds: Double) -> Double { seconds / 3600 }

    @Test func theMarkIsAtTheSampleTheChartReads() async throws {
        let model = await loaded()
        model.scrub(to: hours(52))
        #expect(model.scrubPlace?.coordinate == ChartsFixture.steady[5].coordinate)
        let readout = try #require(model.chart?.readout)
        #expect(readout(hours(52)) == readout(hours(50)))
        model.scrub(to: nil)
        #expect(model.scrubPlace == nil)
    }

    @Test func aGapHasNoPlace() async {
        let first = (0...5).map { ChartsFixture.point(Double($0) * 10, east: 100 + Double($0) * 50) }
        var second = (10...15).map { ChartsFixture.point(Double($0) * 10, east: 500 + Double($0) * 50) }
        second[0].breakBefore = true
        let model = await loaded(first + second)
        model.scrub(to: hours(40))
        #expect(model.scrubPlace != nil)
        model.scrub(to: hours(75))
        #expect(model.scrubPlace == nil)
    }

    @Test func insideAZoneThereIsNoPlaceAlthoughTheChartReads() async throws {
        let model = await loaded()
        let readout = try #require(model.chart?.readout)
        #expect(readout(hours(1)) != nil)
        model.scrub(to: hours(1))
        #expect(model.scrubPlace == nil)
    }

    /// A mark whose edge would reach the zone is left out: zoomed far out the 50 m beside the zone are not enough.
    @Test func theMarkKeepsClearOfAZoneAtTheZoomShown() async throws {
        let model = await loaded()
        model.scrub(to: hours(10))
        let place = try #require(model.scrubPlace)
        let perMetre = MKMapPointsPerMeterAtLatitude(51)
        #expect(place.isClear(radius: 5 * perMetre))
        #expect(!place.isClear(radius: 40 * perMetre))
    }

    @Test func theMarkKeepsClearOfADeletedAreaButNotForALaterVisit() async throws {
        let area = ZoneCircle(centre: ChartsFixture.point(0, east: 600).coordinate, radiusMetres: 50)
        let radius = 40 * MKMapPointsPerMeterAtLatitude(51)
        let after = await loaded(purged: [
            PurgedArea(circle: area, deletedAt: ChartsFixture.start.addingTimeInterval(1000), confirmedAt: nil)
        ])
        after.scrub(to: hours(50))
        let beside = try #require(after.scrubPlace)
        #expect(!beside.isClear(radius: radius))
        // Deleted before the day was recorded: the route is drawn through it, and so is the mark.
        let before = await loaded(purged: [
            PurgedArea(circle: area, deletedAt: ChartsFixture.start.addingTimeInterval(-1000), confirmedAt: nil)
        ])
        before.scrub(to: hours(60))
        let inside = try #require(before.scrubPlace)
        #expect(inside.isClear(radius: radius))
    }

    /// A read brings new rules or another route, so the mark does not outlive it.
    @Test func aNewReadTakesTheMarkAway() async {
        let model = await loaded()
        model.scrub(to: hours(50))
        #expect(model.scrubPlace != nil)
        await model.refresh()
        #expect(model.scrubPlace == nil)
    }
}
#endif
