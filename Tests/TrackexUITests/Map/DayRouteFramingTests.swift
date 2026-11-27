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
        // The visible stretch ends where the drawn mask, slightly larger than the planar circle, cuts the edge.
        #expect(bounds.maxX < mapX(at(east: -149)))
        #expect(bounds.maxX >= mapX(at(east: -501)))
    }

    @Test func aRouteTheDrawnMaskHidesIsNotFramedNearTheLatitudeLimit() {
        // Outside the planar 5 km circle, but inside the larger circle the map draws for it at 84 degrees north.
        let polar = ZoneCircle(centre: Coordinate(latitude: 84, longitude: 10), radiusMetres: 5000)
        let north = { (metres: Double) in Coordinate(latitude: 84 + metres / metresPerDegree, longitude: 10) }
        let route = TrackLine(coordinates: [north(5010), north(5020)], source: .phone, meanSpeed: 5, visits: 1)
        #expect(DayRouteFraming.visibleBounds(of: [route], clipCircles: [polar]).isNull)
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

#if os(iOS) || os(macOS)
/// The Day overlay itself keeps the whole zone dark at the latitude limit while the route outside it draws (#171).
@Suite struct DayOverlayMaskTests {
    @Test func theDayOverlayMasksTheFarEdgeOfAPolarZone() throws {
        let zone = ZoneCircle(centre: Coordinate(latitude: ZoneCircle.maxZoneCentreLatitude, longitude: 10), radiusMetres: 5000)
        let north = { (metres: Double) in Coordinate(latitude: zone.centre.latitude + metres / metresPerDegree, longitude: 10) }
        let renderer = DayOverlayRenderer(overlay: GlowOverlay(), renderer: GlowRenderCore())
        renderer.show(DayOverlayContent(
            day: LocalDay("2026-11-13"),
            lines: [TrackLine(coordinates: [north(4900), north(5300)], source: .phone, meanSpeed: 5, visits: 1)],
            clipCircles: [zone]))
        let projection = MapPointProjection(origin: MKMapRect.world.origin)
        func lit(_ c: Coordinate) throws -> UInt8 {
            let target = projection.point(for: c)
            let size = 64
            let context = try #require(CGContext(
                data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.translateBy(x: CGFloat(size / 2), y: CGFloat(size / 2))
            context.scaleBy(x: 0.1, y: 0.1)
            context.translateBy(x: -target.x, y: -target.y)
            renderer.draw(MKMapRect.world, zoomScale: 0.1, in: context)
            let data = try #require(context.data)
            return data.load(fromByteOffset: (size / 2) * context.bytesPerRow + size / 2, as: UInt8.self)
        }
        #expect(try lit(north(4998)) == 0)
        #expect(try lit(north(5250)) > 0)
    }
}
#endif
