#if os(macOS)
import AppKit
import Foundation
import MapKit
import Testing
import TrackexCore
import TrackexHistory
@testable import TrackexUI

/// Pictures of the sample city (B4, M7, M8): the sample history drawn by both all-time renderers, the local
/// glow lines and the hub route tiles (built here from the same lines), over a flat stand-in for the dark map,
/// at the city centre and at overview. Opt-in: `TRACKEX_MAP_PICTURES=<directory> swift test --filter
/// MapPictureTests` writes `<prefix>-<view>.png` there (`TRACKEX_MAP_PICTURES_PREFIX`, default `map`).
@Suite(.enabled(if: ProcessInfo.processInfo.environment["TRACKEX_MAP_PICTURES"] != nil))
@MainActor
struct MapPictureTests {
    static let directory = ProcessInfo.processInfo.environment["TRACKEX_MAP_PICTURES"] ?? ""
    static let prefix = ProcessInfo.processInfo.environment["TRACKEX_MAP_PICTURES_PREFIX"] ?? "map"
    /// Phone points of the picture and pixels per point.
    static let viewport = CGSize(width: 390, height: 640)
    static let pixelsPerPoint: CGFloat = 2

    @Test func sampleCity() async throws {
        let today = LocalDay(year: 2026, month: 12, day: 9)!
        let history = DemoHistory(today: today)
        let set = try await history.tracks(period: .all, level: 0).value
        let days = set.days
        let centre = DemoHistory.centre
        var lines: [SyntheticWorld.Line] = []
        for (index, day) in days.enumerated() {
            for line in day.lines {
                lines.append(SyntheticWorld.Line(day: index, coordinates: line.coordinates, speed: line.meanSpeed ?? 0))
            }
        }
        let summary = RouteTileSummary(
            revision: "pictures", days: days.map(\.date), vertices: 0,
            bounds: .init(west: -122.2, south: 37.1, east: -121.6, north: 37.6), points: 0)
        let tiles = SyntheticTiles(lines: lines, days: days.map(\.date), summary: summary)
        for (name, zoom) in [("centre", 14.0), ("town", 12.0), ("overview", 10.0)] {
            try draw(local: days, centre: centre, zoom: zoom, name: "local-\(name)")
            try await draw(tiles: tiles, centre: centre, zoom: zoom, name: "tiles-\(name)")
        }
    }

    private func visibleRect(centre: Coordinate, zoom: Double) -> (MKMapRect, Double) {
        let scale = pow(2, zoom - 20)
        let point = MKMapPoint(CLLocationCoordinate2D(latitude: centre.latitude, longitude: centre.longitude))
        let width = Double(Self.viewport.width) / scale, height = Double(Self.viewport.height) / scale
        return (MKMapRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height), scale)
    }

    private func context(for rect: MKMapRect, scale: Double) -> CGContext {
        let width = Int(Self.viewport.width * Self.pixelsPerPoint), height = Int(Self.viewport.height * Self.pixelsPerPoint)
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        // The muted dark map under the veil.
        ctx.setFillColor(CGColor(srgbRed: 0x1E / 255, green: 0x21 / 255, blue: 0x25 / 255, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: Self.pixelsPerPoint * CGFloat(scale), y: -Self.pixelsPerPoint * CGFloat(scale))
        ctx.translateBy(x: -rect.minX, y: -rect.minY)
        return ctx
    }

    private func draw(local days: [DayTrack], centre: Coordinate, zoom: Double, name: String) throws {
        let (rect, scale) = visibleRect(centre: centre, zoom: zoom)
        let renderer = GlowOverlayRenderer(overlay: GlowOverlay(), renderer: GlowRenderCore())
        renderer.invalidationHook.withLock { $0 = { _ in } }
        renderer.show(GlowOverlayContent(days: days, clipCircles: [], revision: 1))
        let ctx = context(for: rect, scale: scale)
        renderer.draw(rect, zoomScale: MKZoomScale(scale), in: ctx)
        try write(ctx, name: name)
    }

    private func draw(tiles: SyntheticTiles, centre: Coordinate, zoom: Double, name: String) async throws {
        let (rect, scale) = visibleRect(centre: centre, zoom: zoom)
        let renderer = RouteTileOverlayRenderer(overlay: RouteTileOverlay(), tiles: tiles)
        renderer.invalidationHook.withLock { $0 = { _ in } }
        renderer.show(enabled: true, clipCircles: [], revision: 1)
        let dataZoom = RouteTileGeometry.dataZoom(for: MKZoomScale(scale))
        let wanted = RouteTileGeometry.keys(in: rect.insetBy(dx: -rect.width / 4, dy: -rect.height / 4), zoom: dataZoom)
        _ = await tiles.load(RouteTileGeometry.toLoad(wanted, from: tiles.cachedTile))
        let ctx = context(for: rect, scale: scale)
        // MapKit draws 256-point tiles; so does this.
        let span = 256 / scale
        var y = (rect.minY / span).rounded(.down) * span
        while y < rect.maxY {
            var x = (rect.minX / span).rounded(.down) * span
            while x < rect.maxX {
                let tile = MKMapRect(x: x, y: y, width: span, height: span)
                ctx.saveGState()
                ctx.clip(to: CGRect(x: tile.minX, y: tile.minY, width: tile.width, height: tile.height))
                renderer.draw(tile, zoomScale: MKZoomScale(scale), in: ctx)
                ctx.restoreGState()
                x += span
            }
            y += span
        }
        renderer.stopLoading()
        try write(ctx, name: name)
    }

    private func write(_ ctx: CGContext, name: String) throws {
        let image = try #require(ctx.makeImage())
        let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(atPath: Self.directory, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: Self.directory).appendingPathComponent("\(Self.prefix)-\(name).png"))
    }
}
#endif
