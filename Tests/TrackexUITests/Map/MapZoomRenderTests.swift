#if os(macOS)
import CoreGraphics
import Foundation
import ImageIO
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

/// A phone screen of the all-time map drawn the way MapKit draws an overlay: one `draw` call per
/// 256 pt tile, each into its own clip, with user space in map points scaled by `zoomScale` and the
/// screen scale. The history is a dense, Health-import-sized set of walks, so the cost of a tile is
/// the cost MapKit pays on the device.
private struct ScreenRender {
    static let tilePoints = 256.0
    static let screenScale = 2.0
    static let widthPoints = 390.0
    static let heightPoints = 844.0

    let metresPerPoint: Double
    let context: CGContext
    let zoomScale: MKZoomScale
    let tiles: [MKMapRect]

    init(centre: Coordinate, metresPerPoint: Double) {
        self.metresPerPoint = metresPerPoint
        let centrePoint = MKMapPoint(CLLocationCoordinate2D(latitude: centre.latitude, longitude: centre.longitude))
        let mapPointsPerPoint = metresPerPoint * MKMapPointsPerMeterAtLatitude(centre.latitude)
        zoomScale = CGFloat(1 / mapPointsPerPoint)
        let origin = MKMapPoint(
            x: centrePoint.x - Self.widthPoints / 2 * mapPointsPerPoint,
            y: centrePoint.y - Self.heightPoints / 2 * mapPointsPerPoint)
        let width = Int(Self.widthPoints * Self.screenScale)
        let height = Int(Self.heightPoints * Self.screenScale)
        context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        // The muted dark map under the overlay.
        context.setFillColor(CGColor(srgbRed: 0.09, green: 0.11, blue: 0.16, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // MapKit's tile grid: tiles of 256 pt at this zoom, aligned to the world origin.
        let span = Self.tilePoints * mapPointsPerPoint
        let screen = MKMapRect(
            x: origin.x, y: origin.y, width: Self.widthPoints * mapPointsPerPoint,
            height: Self.heightPoints * mapPointsPerPoint)
        var tiles: [MKMapRect] = []
        var y = (screen.minY / span).rounded(.down) * span
        while y < screen.maxY {
            var x = (screen.minX / span).rounded(.down) * span
            while x < screen.maxX {
                tiles.append(MKMapRect(x: x, y: y, width: span, height: span))
                x += span
            }
            y += span
        }
        self.tiles = tiles
        // User space of the whole screen: map points, y down, scaled to pixels.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: zoomScale * Self.screenScale, y: -zoomScale * Self.screenScale)
        context.translateBy(x: -origin.x, y: -origin.y)
    }

    /// Draws every tile; returns the slowest tile's draw time in milliseconds.
    func draw(_ renderer: GlowOverlayRenderer) -> Double {
        var slowest = 0.0
        for tile in tiles {
            context.saveGState()
            context.clip(to: CGRect(x: tile.minX, y: tile.minY, width: tile.width, height: tile.height))
            let start = DispatchTime.now().uptimeNanoseconds
            renderer.draw(tile, zoomScale: zoomScale, in: context)
            slowest = max(slowest, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            context.restoreGState()
        }
        return slowest
    }

    /// The pixels drawn over the map: any that differs from the dark fill under them, whatever the band colour (the
    /// walking fixture is a cool stroke, so a warm-pixel test would count none of it).
    func litPixels() -> Int {
        Self.litPixels(in: UnsafeRawBufferPointer(start: context.data!, count: context.bytesPerRow * context.height))
    }

    /// The RGBA pixels of `bytes` with a channel more than 40 from the fill of `init`: 23, 28 and 41 are 0.09, 0.11 and
    /// 0.16 of 255.
    static func litPixels(in bytes: UnsafeRawBufferPointer) -> Int {
        var count = 0
        for index in stride(from: 0, to: bytes.count, by: 4)
        where abs(Int(bytes[index]) - 23) > 40 || abs(Int(bytes[index + 1]) - 28) > 40 || abs(Int(bytes[index + 2]) - 41) > 40 {
            count += 1
        }
        return count
    }

    func writePNG(to url: URL) throws {
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
    }
}

/// A deterministic history of wandering walks around the fixture origin, `spacing` metres between
/// vertices, as the hub serves it at a level of that tolerance.
private func walks(days: Int, steps: Int, spacing: Double) -> [DayTrack] {
    var seed: UInt64 = 0x5EED
    func random() -> Double {
        seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Double(seed >> 11) / Double(1 << 53)
    }
    var result: [DayTrack] = []
    for index in 0..<days {
        var east = (random() - 0.5) * 30_000
        var north = (random() - 0.5) * 30_000
        var heading = random() * 2 * .pi
        var metres: [(Double, Double)] = []
        for _ in 0..<steps {
            metres.append((east, north))
            heading += (random() - 0.5) * 0.02 * spacing
            east += cos(heading) * spacing
            north += sin(heading) * spacing
        }
        let date = LocalDay(year: 2022 + index / 336, month: index / 28 % 12 + 1, day: index % 28 + 1)!
        result.append(DayTrack(date: date, lines: [MapFixture.line(metres, speed: 1.4)]))
    }
    return result
}

@Suite("Map routes at every zoom")
struct MapZoomRenderTests {
    /// City to country: metres per screen point, with the simplification level the map asks for.
    static let zooms: [(name: String, metresPerPoint: Double)] = [
        ("1-city", 4), ("2-town", 16), ("3-region", 128), ("4-country", 1024)
    ]

    @Test("A pixel counts as lit when one channel is more than 40 from the map's fill")
    func litPixelThreshold() {
        // Every channel 40 above and blue 40 below, whatever the alpha: none is lit.
        let near: [UInt8] = [23, 28, 41, 255, 63, 68, 81, 255, 23, 28, 1, 0]
        #expect(near.withUnsafeBytes { ScreenRender.litPixels(in: $0) } == 0)
        // One channel at a time 41 above, then blue 41 below: all four are lit.
        let away: [UInt8] = [64, 28, 41, 255, 23, 69, 41, 255, 23, 28, 82, 255, 23, 28, 0, 255]
        #expect((near + away).withUnsafeBytes { ScreenRender.litPixels(in: $0) } == 4)
    }

    /// Renders a Health-import-sized history at four zooms from city to country, writes each screen
    /// to `TRACKEX_MAP_SHOTS` and prints the slowest tile. Opt-in, because it is a measurement.
    @Test(
        "A large history is drawn at every zoom; the slowest tile is printed",
        .enabled(if: ProcessInfo.processInfo.environment["TRACKEX_MAP_SHOTS"] != nil))
    func largeHistoryAtEveryZoom() throws {
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TRACKEX_MAP_SHOTS"]!)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Level 0 (2 m) for the near zooms, level 3 (60 m) for the far ones, as `MapSimplification` picks.
        let dense = walks(days: 400, steps: 4000, spacing: 2)
        let sparse = walks(days: 400, steps: 160, spacing: 50)
        for zoom in Self.zooms {
            let days = MapSimplification.level(metresPerPoint: zoom.metresPerPoint) <= 1 ? dense : sparse
            let renderer = GlowOverlayRenderer(overlay: GlowOverlay(), renderer: GlowRenderCore())
            renderer.show(GlowOverlayContent(days: days, clipCircles: [], revision: 1))
            // The fastest of three screens, so other work on the host does not count.
            var slowest = Double.infinity
            var screen = ScreenRender(centre: MapFixture.coordinate(0, 0), metresPerPoint: zoom.metresPerPoint)
            for attempt in 0..<3 {
                if attempt > 0 { screen = ScreenRender(centre: MapFixture.coordinate(0, 0), metresPerPoint: zoom.metresPerPoint) }
                slowest = min(slowest, screen.draw(renderer))
            }
            let lit = screen.litPixels()
            print("map-zoom \(zoom.name): tiles \(screen.tiles.count) slowest tile \(Int(slowest)) ms lit \(lit)")
            try screen.writePNG(to: directory.appendingPathComponent("map-\(zoom.name).png"))
            #expect(lit > 0, "routes drawn at \(zoom.name)")
        }
    }
}
#endif
