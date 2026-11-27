#if os(iOS) || os(macOS)
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

private let metresPerDegree = Contract.earthRadiusMetres * .pi / 180

/// The Day camera frames what the renderer draws: no edge it drops at the antimeridian, and the visible stretch of
/// an edge the drawn mask cuts, from the cut on (round 3 medium 5).
@Suite struct DayFramingSeamTests {
    @Test func anEdgeTheRendererDropsAtTheAntimeridianIsNotFramed() {
        let line = TrackLine(
            coordinates: [Coordinate(latitude: 0, longitude: 179.998), Coordinate(latitude: 0, longitude: -179.998)],
            source: .phone, meanSpeed: 5, visits: 1)
        #expect(DayRouteFraming.visibleBounds(of: [line], clipCircles: []).isNull)
    }

    @Test func theVisibleStretchOfAMaskedEdgeIsFramedFromTheCut() {
        let centre = Coordinate(latitude: ZoneCircle.maxZoneCentreLatitude, longitude: 10)
        let zone = ZoneCircle(centre: centre, radiusMetres: 5000)
        func north(_ metres: Double) -> Coordinate {
            Coordinate(latitude: centre.latitude + metres / metresPerDegree, longitude: 10)
        }
        let line = TrackLine(coordinates: [north(5010), north(6000)], source: .phone, meanSpeed: 5, visits: 1)
        let bounds = DayRouteFraming.visibleBounds(of: [line], clipCircles: [zone])

        let projection = MapPointProjection(origin: MKMapRect.world.origin)
        let maskEdge = projection.point(for: centre).y - zone.radiusMetres * Double(projection.unitsPerMetre(across: zone))
        // Map y grows southward: the stretch runs from the mask's edge north to the far vertex.
        #expect(!bounds.isNull)
        #expect(abs(bounds.maxY - maskEdge) < 1)
        #expect(abs(bounds.minY - projection.point(for: north(6000)).y) < 1)
    }
}
#endif
