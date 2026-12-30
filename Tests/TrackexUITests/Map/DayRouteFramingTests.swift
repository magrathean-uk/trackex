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
