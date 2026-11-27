#if os(iOS) || os(macOS)
import CoreGraphics
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

/// The map clips a zone over the antimeridian on both edges of the world (round 2 blocker 7).
@Suite struct MapWrapClipTests {
    private func lit(at coordinate: Coordinate, zone: ZoneCircle) throws -> UInt8 {
        let projection = MapPointProjection(origin: MKMapRect.world.origin)
        let target = projection.point(for: coordinate)
        let size = 64
        let context = try #require(CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.translateBy(x: CGFloat(size / 2), y: CGFloat(size / 2))
        context.scaleBy(x: 0.1, y: 0.1)
        context.translateBy(x: -target.x, y: -target.y)
        GlowRenderCore.clipOut([zone], projection: projection, in: context)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: target.x - 20, y: target.y - 20, width: 40, height: 40))
        let data = try #require(context.data)
        return data.load(fromByteOffset: (size / 2) * context.bytesPerRow + size / 2, as: UInt8.self)
    }

    @Test func aZoneOverTheAntimeridianIsClippedOnBothSides() throws {
        let zone = ZoneCircle(centre: Coordinate(latitude: 0, longitude: 179.9995), radiusMetres: 150)
        #expect(try lit(at: Coordinate(latitude: 0, longitude: 179.9998), zone: zone) == 0)
        // About 78 m from the centre, across the antimeridian.
        #expect(try lit(at: Coordinate(latitude: 0, longitude: -179.9998), zone: zone) == 0)
        #expect(try lit(at: Coordinate(latitude: 0, longitude: -179.99), zone: zone) > 0)
    }
}
#endif
