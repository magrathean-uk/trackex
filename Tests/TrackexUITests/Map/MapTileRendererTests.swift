import CoreGraphics
import Foundation
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

private func tile(_ key: RouteTileKey, _ segments: [[Int16]]) -> RouteTile {
    RouteTile(key: key, segments: RouteTileSegment.bytes(segments.map { RouteTileSegment(x1: $0[0], y1: $0[1], x2: $0[2], y2: $0[3]) }))
}

/// The world pixel of `coordinate` at zoom `z` (Web Mercator, 512-pixel tiles).
private func worldPixel(_ coordinate: Coordinate, z: Int32) -> (x: Double, y: Double) {
    let size = Double(Int64(1) << z) * 512
    let radians = coordinate.latitude * .pi / 180
    return ((coordinate.longitude + 180) / 360 * size, (1 - log(tan(radians) + 1 / cos(radians)) / .pi) / 2 * size)
}

@MainActor
@Suite struct MapTileRendererTests {
    /// #180: the same zone safety through the production tile renderer: a cached tile with a line through a
    /// zone is drawn by `RouteTileOverlayRenderer.draw` into one MapKit draw tile, and no pixel inside the zone
    /// is lit while the line outside it is. Fails when the renderer stops clipping.
    @Test func theTileRendererLeavesNoPixelLitInsideAZone() throws {
        let zoom: Int32 = 14
        let world = worldPixel(Coordinate(latitude: 10, longitude: -30), z: zoom)
        let key = RouteTileKey(z: zoom, x: Int32(world.x / 512), y: Int32(world.y / 512))!
        // One straight line across the tile's middle row, in tile pixels.
        let cached = tile(key, [[0, 256, 511, 256]])
        let tiles = StubTiles(RouteTileRefresh(tilesAllowed: true, pending: []), tiles: [cached])
        let renderer = RouteTileOverlayRenderer(overlay: RouteTileOverlay(), tiles: tiles)

        // The zone sits on the tile's centre with a radius of about 40 pixels.
        let mapRect = RouteTileGeometry.mapRect(key)
        let perPixel = mapRect.width / 512
        let centre = MKMapPoint(x: mapRect.minX + 256 * perPixel, y: mapRect.minY + 256 * perPixel).coordinate
        let radius = 40 * perPixel / MKMapPointsPerMeterAtLatitude(centre.latitude)
        let zone = ZoneCircle(centre: Coordinate(latitude: centre.latitude, longitude: centre.longitude), radiusMetres: radius)
        renderer.show(enabled: true, clipCircles: [zone], revision: 1)

        // One draw tile at the zoom scale whose data zoom is the tile's: one bitmap pixel per tile pixel.
        let zoomScale = MKZoomScale(512 / mapRect.width)
        #expect(RouteTileGeometry.dataZoom(for: zoomScale) == zoom)
        let size = 512
        let context = try #require(CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        // As MapKit sets it up: map points relative to the overlay's origin (the world's), rows downwards.
        context.translateBy(x: 0, y: CGFloat(size))
        context.scaleBy(x: zoomScale, y: -zoomScale)
        context.translateBy(x: -mapRect.minX, y: -mapRect.minY)
        renderer.draw(mapRect, zoomScale: zoomScale, in: context)

        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        func alpha(_ x: Int, _ y: Int) -> UInt8 { pixels[(y * size + x) * 4 + 3] }
        #expect(alpha(256, 256) == 0, "the zone's centre")
        #expect(alpha(230, 256) == 0 && alpha(282, 256) == 0, "inside the zone, either side")
        #expect(alpha(40, 256) > 0 && alpha(470, 256) > 0, "the line outside the zone is drawn")
    }
}
