import Testing
import TrackexCore
@testable import TrackexUI

/// B1: the Zones map without a location fix opens on the owner's history or region, never on 0 N 0 E.
@Suite struct ZoneStartTests {
    private func day(_ date: String, _ points: [(Double, Double)]) -> DayTrack {
        DayTrack(date: LocalDay(date)!, lines: [
            TrackLine(coordinates: points.map { Coordinate(latitude: $0.0, longitude: $0.1) }, source: .phone, meanSpeed: 5, visits: 1)
        ])
    }

    private let region = ZoneStartView(centre: Coordinate(latitude: 47.5, longitude: 19.0), distanceMetres: 400_000)

    @Test func theLastRecordedPointComesFirst() throws {
        let history = [day("2026-03-01", [(51.5, -0.1)]), day("2026-04-01", [(10, 20), (52.2, 0.1)])]
        let view = try #require(ZoneStart.resolve(history: history, deviceRegion: region))
        #expect(view.centre == Coordinate(latitude: 52.2, longitude: 0.1))
        #expect(view.distanceMetres == ZoneStart.streetDistance)
    }

    @Test func aDayWithoutLinesIsSkipped() throws {
        let history = [day("2026-03-01", [(51.5, -0.1)]), DayTrack(date: LocalDay("2026-04-01")!, lines: [])]
        let view = try #require(ZoneStart.resolve(history: history, deviceRegion: nil))
        #expect(view.centre == Coordinate(latitude: 51.5, longitude: -0.1))
    }

    @Test func noHistoryFallsBackToTheDeviceRegionWithinTheCameraRange() throws {
        let view = try #require(ZoneStart.resolve(history: [], deviceRegion: region))
        #expect(view.centre == region.centre)
        #expect(view.distanceMetres == ZoneStart.maximumDistance)
    }

    @Test func nothingKnownGivesNoStart() {
        #expect(ZoneStart.resolve(history: [], deviceRegion: nil) == nil)
    }

    /// APP-11: Add Zone Here is ready only once the camera has stopped on the resolved start, not on the old cross.
    @Test func readinessWaitsForTheCameraToSettleOnTheStart() {
        let view = ZoneStartView(centre: Coordinate(latitude: 51.5, longitude: -0.1), distanceMetres: 1000)
        #expect(!ZoneStart.hasSettled(on: view, centre: Coordinate(latitude: 0, longitude: 0)))
        #expect(!ZoneStart.hasSettled(on: view, centre: Coordinate(latitude: 51.6, longitude: -0.1)))
        #expect(ZoneStart.hasSettled(on: view, centre: Coordinate(latitude: 51.500_01, longitude: -0.1)))
    }

    /// APP-11: when MapKit settles on a real user location while the shell's start is still unknown, that stop
    /// readies Add Zone Here too; a stop anywhere else (the old view) still does not.
    @Test func aSettleOnTheRealUserLocationIsReadyToo() {
        let target = ZoneStartView(centre: Coordinate(latitude: 51.5, longitude: -0.1), distanceMetres: 1000)
        let user = Coordinate(latitude: 48.85, longitude: 2.35)
        #expect(ZoneStart.isReady(stopAt: user, distanceMetres: 1000, target: target, userLocation: user))
        #expect(ZoneStart.isReady(stopAt: target.centre, distanceMetres: 1000, target: target, userLocation: user))
        #expect(!ZoneStart.isReady(stopAt: Coordinate(latitude: 0, longitude: 0), distanceMetres: 1000, target: target, userLocation: user))
        #expect(!ZoneStart.isReady(stopAt: user, distanceMetres: 1000, target: target, userLocation: nil))
    }
}
