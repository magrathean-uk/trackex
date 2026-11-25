#if os(macOS)
import CoreGraphics
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

/// Draws the glow overlay the way MapKit draws a tile: a context whose user space is map points of
/// `mapRect`, scaled by `zoomScale` to pixels, y down.
private struct Tile {
    static let size = 512
    let mapRect: MKMapRect
    let zoomScale: MKZoomScale
    let context: CGContext

    init(centre: Coordinate, metresAcross: Double) {
        let centrePoint = MKMapPoint(CLLocationCoordinate2D(latitude: centre.latitude, longitude: centre.longitude))
        let width = metresAcross * MKMapPointsPerMeterAtLatitude(centre.latitude)
        mapRect = MKMapRect(x: centrePoint.x - width / 2, y: centrePoint.y - width / 2, width: width, height: width)
        zoomScale = CGFloat(Double(Self.size) / width)
        context = CGContext(
            data: nil, width: Self.size, height: Self.size, bitsPerComponent: 8, bytesPerRow: Self.size * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.translateBy(x: 0, y: CGFloat(Self.size))
        context.scaleBy(x: zoomScale, y: -zoomScale)
        context.translateBy(x: -mapRect.origin.x, y: -mapRect.origin.y)
    }

    /// Position in pixels (x right, y down from the top) of a coordinate.
    func position(_ coordinate: Coordinate) -> (x: Double, y: Double) {
        let point = MKMapPoint(CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude))
        return ((point.x - mapRect.origin.x) * zoomScale, (point.y - mapRect.origin.y) * zoomScale)
    }

    /// The pixel (column, row from the top) holding a coordinate.
    func pixel(_ coordinate: Coordinate) -> (x: Int, y: Int) {
        let position = position(coordinate)
        return (Int(position.x), Int(position.y))
    }

    func level(x: Int, y: Int) -> Int {
        let data = context.data!.assumingMemoryBound(to: UInt8.self)
        let index = y * context.bytesPerRow + x * 4
        return Int(data[index]) + Int(data[index + 1]) + Int(data[index + 2])
    }

    /// Lit pixels lying wholly within `radiusMetres` (on the contract sphere) of `centre`; the
    /// one-pixel margin leaves out the antialiased rim.
    func litPixels(within radiusMetres: Double, of centre: Coordinate) -> Int {
        let middle = position(centre)
        let radius = radiusMetres * sphereUnitsPerMetre(centre.latitude) * zoomScale - 1
        var count = 0
        for y in 0..<Self.size {
            for x in 0..<Self.size {
                let dx = Double(x) + 0.5 - middle.x
                let dy = Double(y) + 0.5 - middle.y
                if (dx * dx + dy * dy).squareRoot() < radius, level(x: x, y: y) > 0 { count += 1 }
            }
        }
        return count
    }

    func totalLit() -> Int {
        var count = 0
        for y in 0..<Self.size { for x in 0..<Self.size where level(x: x, y: y) > 0 { count += 1 } }
        return count
    }
}

@Suite("Map overlay renderer")
struct MapOverlayTests {
    private func renderer(_ days: [DayTrack], clip: [ZoneCircle]) -> GlowOverlayRenderer {
        let renderer = GlowOverlayRenderer(overlay: GlowOverlay(), renderer: GlowRenderCore())
        renderer.show(GlowOverlayContent(days: days, clipCircles: clip, revision: 1))
        return renderer
    }

    @Test("Routes are drawn through GlowRenderCore with the zones cut out")
    func clipsZones() {
        let zone = ZoneCircle(centre: MapFixture.coordinate(0, 0), radiusMetres: 150)
        let days = [DayTrack(date: MapFixture.day("2026-11-13"), lines: [
            MapFixture.line([(-900, 0), (0, 0), (900, 0)], speed: 12),
            MapFixture.line([(-900, -100), (900, 100)], speed: 30)
        ])]
        let tile = Tile(centre: MapFixture.coordinate(0, 0), metresAcross: 2000)
        renderer(days, clip: [zone]).draw(tile.mapRect, zoomScale: tile.zoomScale, in: tile.context)

        let outside = tile.pixel(MapFixture.coordinate(-600, 0))
        #expect(tile.level(x: outside.x, y: outside.y) > 0)
        #expect(tile.litPixels(within: zone.radiusMetres, of: zone.centre) == 0)
    }

    @Test("A line crossing a tile with no vertex in it is drawn; a tile away from every line is empty")
    func culling() {
        let days = [DayTrack(date: MapFixture.day("2026-11-13"), lines: [
            MapFixture.line([(-5000, 0), (5000, 0)])
        ])]
        let crossing = Tile(centre: MapFixture.coordinate(0, 0), metresAcross: 1000)
        let overlay = renderer(days, clip: [])
        overlay.draw(crossing.mapRect, zoomScale: crossing.zoomScale, in: crossing.context)
        #expect(crossing.totalLit() > 0)

        let away = Tile(centre: MapFixture.coordinate(0, 4000), metresAcross: 1000)
        overlay.draw(away.mapRect, zoomScale: away.zoomScale, in: away.context)
        #expect(away.totalLit() == 0)
    }

    @Test("Showing new content replaces what is drawn")
    func showReplaces() {
        let overlay = renderer(MapFixture.days(["2026-11-13"]), clip: [])
        overlay.show(.empty)
        #expect(overlay.revision == 0)
        let tile = Tile(centre: MapFixture.coordinate(0, 0), metresAcross: 3000)
        overlay.draw(tile.mapRect, zoomScale: tile.zoomScale, in: tile.context)
        #expect(tile.totalLit() == 0)
    }

    @Test(
        "A 5 km clip circle covers its whole zone, measured on the contract sphere",
        arguments: [0.0, 51, 70, -45, 84, -84])
    func clipScaleCoversZone(latitude: Double) {
        let projection = MapPointProjection(origin: MKMapRect.world.origin)
        let centre = Coordinate(latitude: latitude, longitude: 10)
        let radiusMetres = 5000.0
        let drawn = Double(projection.unitsPerMetre(across: ZoneCircle(centre: centre, radiusMetres: radiusMetres))) * radiusMetres
        let middle = projection.point(for: centre)
        for bearing in stride(from: 0.0, to: 360, by: 15) {
            let rim = projection.point(for: destination(from: centre, metres: radiusMetres, bearing: bearing))
            let distance = Double(hypot(rim.x - middle.x, rim.y - middle.y))
            #expect(distance <= drawn, "bearing \(bearing)")
        }
        // The margin stays small: under half a percent over the scale at the zone's poleward edge.
        let edge = abs(latitude) + radiusMetres / Contract.earthRadiusMetres * 180 / .pi
        #expect(drawn <= radiusMetres * sphereUnitsPerMetre(edge) * 1.005)
    }

    @Test("A route just inside a 5 km zone at the latitude limit is clipped out of the drawing")
    func clipHoldsAtLatitudeLimit() throws {
        // Review of d436696, blocker 4: 4,998 m poleward of a zone centred at 84 degrees projects beyond a circle
        // scaled at the centre (5,016.75 m against 5,012.50 m), so the route showed inside its zone.
        for latitude in [ZoneCircle.maxZoneCentreLatitude, -ZoneCircle.maxZoneCentreLatitude] {
            let projection = MapPointProjection(origin: MKMapRect.world.origin)
            let zone = ZoneCircle(centre: Coordinate(latitude: latitude, longitude: 10), radiusMetres: 5000)
            let inside = projection.point(for: destination(from: zone.centre, metres: 4998, bearing: latitude > 0 ? 0 : 180))
            let size = 64
            let context = try #require(CGContext(
                data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            // One pixel per 10 map points (about 0.15 m here), centred on the point.
            context.translateBy(x: CGFloat(size / 2), y: CGFloat(size / 2))
            context.scaleBy(x: 0.1, y: 0.1)
            context.translateBy(x: -inside.x, y: -inside.y)
            GlowRenderCore.clipOut([zone], projection: projection, in: context)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: inside.x - 20, y: inside.y - 20, width: 40, height: 40))
            let data = try #require(context.data)
            let lit = data.load(fromByteOffset: (size / 2) * context.bytesPerRow + size / 2, as: UInt8.self)
            #expect(lit == 0, "latitude \(latitude)")
        }
    }
}

/// Map points per metre on the contract sphere (the hub's metres) at a latitude.
private func sphereUnitsPerMetre(_ latitude: Double) -> Double {
    MKMapSize.world.width / (2 * .pi * Contract.earthRadiusMetres * cos(latitude * .pi / 180))
}

/// The point `metres` away along a great circle on the contract sphere.
private func destination(from start: Coordinate, metres: Double, bearing: Double) -> Coordinate {
    let delta = metres / Contract.earthRadiusMetres
    let theta = bearing * .pi / 180
    let phi1 = start.latitude * .pi / 180
    let lambda1 = start.longitude * .pi / 180
    let phi2 = asin(sin(phi1) * cos(delta) + cos(phi1) * sin(delta) * cos(theta))
    let lambda2 = lambda1 + atan2(sin(theta) * sin(delta) * cos(phi1), cos(delta) - sin(phi1) * sin(phi2))
    return Coordinate(latitude: phi2 * 180 / .pi, longitude: lambda2 * 180 / .pi)
}
#endif
