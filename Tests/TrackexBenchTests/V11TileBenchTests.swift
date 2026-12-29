#if os(macOS)
import CoreGraphics
import Foundation
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

/// v1.1 map-at-scale benchmark, route tiles (B3.1): decodes the payload v2 tiles the hub benchmark dumped
/// (`<dir>/<size>/tiles/<set>-<z>-<x>-<y>.bin`) and draws each whole tile with `RouteTileOverlayRenderer`
/// into a bitmap of 1024 pixels a side, the tile at two device pixels per tile pixel. It reports the
/// slowest and mean tile draw (macOS CoreGraphics: it ranks, a device run settles), the footprint with
/// every tile decoded and the sampled peak. Off unless TRACKEX_V11_DIR and TRACKEX_V11_TILES (the size
/// folder) are set.
@Suite(
    "v1.1 route tile draw benchmark",
    .enabled(if: ProcessInfo.processInfo.environment["TRACKEX_V11_TILES"] != nil
        && ProcessInfo.processInfo.environment["TRACKEX_V11_DIR"] != nil))
struct V11TileBenchTests {
    @Test("Decode and draw every dumped tile")
    func drawEveryDumpedTile() throws {
        let env = ProcessInfo.processInfo.environment
        let directory = URL(fileURLWithPath: try #require(env["TRACKEX_V11_DIR"]))
        let folder = try #require(env["TRACKEX_V11_TILES"])
        let tilesDirectory = directory.appendingPathComponent(folder).appendingPathComponent("tiles")
        let files = try FileManager.default.contentsOfDirectory(at: tilesDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "bin" }.sorted { $0.path < $1.path }
        try #require(!files.isEmpty, "no tiles under \(tilesDirectory.path)")
        let meter = FootprintMeter()
        defer { meter.sampler.stop() }
        var tiles: [(String, RouteTile)] = []
        for file in files {
            let parts = file.deletingPathExtension().lastPathComponent.split(separator: "-")
            let numbers = parts.suffix(3).compactMap { Int32($0) }
            let key = try #require(numbers.count == 3 ? RouteTileKey(z: numbers[0], x: numbers[1], y: numbers[2]) : nil)
            let tile = try RouteTilePayload.decode(Data(contentsOf: file), for: key)
            tiles.append((parts.dropLast(3).joined(separator: "-"), tile))
        }
        var row: [String: Double] = ["held_mib": meter.heldMiB(), "tiles": Double(tiles.count)]
        var bySet: [String: [Double]] = [:]
        var segments: [String: Int] = [:]
        for (set, tile) in tiles {
            // Fastest of two draws (the machine is shared).
            let seconds = min(try BenchTileDraw.seconds(tile), try BenchTileDraw.seconds(tile))
            bySet[set, default: []].append(seconds)
            segments[set] = max(segments[set] ?? 0, tile.segmentCount)
        }
        for (set, times) in bySet {
            row["\(set)_max_draw_ms"] = (times.max() ?? 0) * 1_000
            row["\(set)_mean_draw_ms"] = times.reduce(0, +) / Double(times.count) * 1_000
            row["\(set)_max_segments"] = Double(segments[set] ?? 0)
        }
        row["peak_mib"] = meter.peakMiB()
        let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
        print("V11-TILES \(folder) \(String(bytes: data, encoding: .utf8) ?? "")")
    }
}

/// One whole tile drawn by the production renderer, so the stroke order, widths, alpha, halo, v1 fallback and
/// segment budget are those of the map. The tile is shown at its own data zoom, two device pixels a point.
enum BenchTileDraw {
    static let side = 1_024

    /// Holds the one tile in memory and never loads another.
    private final class Source: RouteTileProviding {
        let tile: RouteTile
        init(_ tile: RouteTile) { self.tile = tile }
        func cachedTile(_ key: RouteTileKey) -> RouteTile? { key == tile.key ? tile : nil }
        func load(_ keys: [RouteTileKey]) async -> [RouteTileKey] { [] }
        func refresh() async -> RouteTileRefresh { RouteTileRefresh(tilesAllowed: true, pending: []) }
        func trimMemory() {}
    }

    /// Draws `tile` into a fresh bitmap; the bitmap and the seconds the draw took.
    static func draw(_ tile: RouteTile) throws -> (context: CGContext, seconds: Double) {
        let context = try #require(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let renderer = RouteTileOverlayRenderer(overlay: RouteTileOverlay(), tiles: Source(tile))
        defer { renderer.stopLoading() }
        renderer.invalidationHook.withLock { $0 = { _ in } }
        renderer.show(enabled: true, clipCircles: [], revision: 1)
        let rect = RouteTileGeometry.mapRect(tile.key)
        let pixelsPerMapPoint = CGFloat(Double(side) / rect.width)
        context.scaleBy(x: pixelsPerMapPoint, y: pixelsPerMapPoint)
        context.translateBy(x: -rect.minX, y: -rect.minY)
        let started = Date()
        renderer.draw(rect, zoomScale: MKZoomScale(RouteTileGeometry.tilePixels / rect.width), in: context)
        _ = context.makeImage()
        return (context, Date().timeIntervalSince(started))
    }

    static func seconds(_ tile: RouteTile) throws -> Double { try draw(tile).seconds }
}
#endif
