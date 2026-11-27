#if os(iOS) || os(macOS)
import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// A Days thumbnail never draws an antimeridian crossing as a line around the world (round 2 blocker 8).
@Suite struct DayThumbnailWrapTests {
    @Test func aCrossingIsDrawnTheShortWayAndMissesAZoneAtGreenwich() {
        let date = LocalDay(year: 2026, month: 11, day: 23)!
        let line = TrackLine(
            coordinates: [Coordinate(latitude: 0, longitude: 179.998), Coordinate(latitude: 0, longitude: -179.998)],
            source: .phone, meanSpeed: 2, visits: 1)
        let greenwich = ZoneCircle(centre: Coordinate(latitude: 0, longitude: 0), radiusMetres: 150)
        let pieces = ThumbnailFragment.fragments(DayTrack(date: date, lines: [line]), clipCircles: [greenwich])
        let points = pieces.flatMap(\.points)
        #expect(!points.isEmpty)
        for piece in pieces {
            for (a, b) in zip(piece.points, piece.points.dropFirst()) { #expect(abs(b.longitude - a.longitude) <= 180) }
        }
        #expect(Set(points.map { $0.longitude > 0 }).count == 1)
    }
}
#endif
