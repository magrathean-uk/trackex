#if os(iOS) || os(macOS)
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

private let metresPerDegree = Contract.earthRadiusMetres * .pi / 180

private func at(east: Double) -> Coordinate {
    Coordinate(latitude: 50, longitude: 10 + east / (metresPerDegree * cos(50 * Double.pi / 180)))
}

private func line(_ easts: [Double]) -> TrackLine {
    TrackLine(coordinates: easts.map(at(east:)), source: .phone, meanSpeed: 5, visits: 1)
}

private func mapX(_ c: Coordinate) -> Double {
    MKMapPoint(CLLocationCoordinate2D(latitude: c.latitude, longitude: c.longitude)).x
}

/// The Day camera frames only the route a zone leaves visible (#172), and the Day map's clip covers a whole zone
/// near the latitude limit (#171).
@Suite struct DayRouteFramingTests {
    private let zone = ZoneCircle(centre: at(east: 0), radiusMetres: 150)

    @Test func aFullyHiddenRouteGivesNothingToFrame() {
        let bounds = DayRouteFraming.visibleBounds(of: [line([-100, -50, 0, 60, 120])], clipCircles: [zone])
        #expect(bounds.isNull)
    }

    @Test func aPartlyHiddenRouteFramesOnlyItsVisiblePart() {
        let route = line([-1000, -500, 50, 100])
        let bounds = DayRouteFraming.visibleBounds(of: [route], clipCircles: [zone])
        #expect(!bounds.isNull)
        #expect(abs(bounds.minX - mapX(at(east: -1000))) < 1)
        #expect(bounds.maxX < mapX(at(east: -149)))
        #expect(bounds.maxX > mapX(at(east: -151)))
    }

    @Test func withoutZonesTheWholeRouteIsFramed() {
        let bounds = DayRouteFraming.visibleBounds(of: [line([-1000, 100])], clipCircles: [])
        #expect(abs(bounds.minX - mapX(at(east: -1000))) < 1)
        #expect(abs(bounds.maxX - mapX(at(east: 100))) < 1)
    }

    @Test func theDayClipHoldsTheFarEdgeOfAZoneAtTheLatitudeLimit() {
        let centre = Coordinate(latitude: ZoneCircle.maxZoneCentreLatitude, longitude: 10)
        let zone = ZoneCircle(centre: centre, radiusMetres: 5000)
        let projection = MapPointProjection(origin: MKMapRect.world.origin)
        let drawn = zone.radiusMetres * Double(projection.unitsPerMetre(across: zone))
        let edge = Coordinate(latitude: centre.latitude + zone.radiusMetres / metresPerDegree, longitude: 10)
        let reach = projection.point(for: centre).y - projection.point(for: edge).y
        #expect(drawn >= Double(reach))
    }
}
#endif
