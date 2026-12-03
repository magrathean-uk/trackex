#if os(macOS)
import CoreGraphics
import Foundation
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

/// v1.1 map-at-scale benchmark, route tiles (B3.1): decodes the payload v2 tiles the hub benchmark dumped
/// (`<dir>/<size>/tiles/<set>-<z>-<x>-<y>.bin`) and draws each whole tile as `RouteTileOverlayRenderer`
/// does (butt caps, bevel joins, a halo and a core stroke per speed band and visits, additive blending)
/// into a bitmap of 1024 pixels a side, the tile at two device pixels per tile pixel. It reports the
/// slowest and mean tile draw (macOS CoreGraphics: it ranks, a device run settles) and the footprint with
/// every tile decoded. Off unless TRACKEX_V11_DIR and TRACKEX_V11_TILES (the size folder) are set.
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
        let baseline = footprintBytes()
        var tiles: [(String, RouteTile)] = []
        for file in files {
            let parts = file.deletingPathExtension().lastPathComponent.split(separator: "-")
            let numbers = parts.suffix(3).compactMap { Int32($0) }
            let key = try #require(numbers.count == 3 ? RouteTileKey(z: numbers[0], x: numbers[1], y: numbers[2]) : nil)
            let tile = try RouteTilePayload.decode(Data(contentsOf: file), for: key)
            tiles.append((parts.dropLast(3).joined(separator: "-"), tile))
        }
        let heldMiB = mebibytes(footprintBytes() &- baseline)
        var row: [String: Double] = ["held_mib": heldMiB, "tiles": Double(tiles.count)]
        var bySet: [String: [Double]] = [:]
        var segments: [String: Int] = [:]
        for (set, tile) in tiles {
            // Fastest of two draws (the machine is shared).
            let seconds = min(try draw(tile), try draw(tile))
            bySet[set, default: []].append(seconds)
            segments[set] = max(segments[set] ?? 0, tile.segmentCount)
        }
        for (set, times) in bySet {
            row["\(set)_max_draw_ms"] = (times.max() ?? 0) * 1_000
            row["\(set)_mean_draw_ms"] = times.reduce(0, +) / Double(times.count) * 1_000
            row["\(set)_max_segments"] = Double(segments[set] ?? 0)
        }
        row["peak_mib"] = mebibytes(footprintBytes() &- baseline)
        let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
        print("V11-TILES \(folder) \(String(bytes: data, encoding: .utf8) ?? "")")
    }

    /// One whole-tile draw as the renderer strokes it; the seconds it took.
    private func draw(_ tile: RouteTile) throws -> Double {
        let side = 1_024
        let context = try #require(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let rect = RouteTileGeometry.mapRect(tile.key)
        let zoomScale = CGFloat(Double(side) / rect.width)
        context.scaleBy(x: zoomScale, y: zoomScale)
        let started = Date()
        let lineWidth = GlowOverlayContent.lineWidthPoints * 2 / zoomScale
        context.setBlendMode(.plusLighter)
        context.setLineCap(.butt)
        context.setLineJoin(.bevel)
        var budget = RouteTileGeometry.maxSegmentsPerDraw
        let paths = RouteTileGeometry.paths(
            of: tile, within: rect, origin: rect.origin, byBand: true, budget: &budget)
        for (stroke, batches) in paths {
            let colour = RouteTileGeometry.colour(band: stroke.band)
            let alpha = TrackexRoute.coreAlpha(base: GlowOverlayContent.baseAlpha, visits: stroke.visits)
            for path in batches {
                for (width, a) in [(lineWidth * TrackexRoute.haloWidthFactor, alpha * TrackexRoute.haloAlpha), (lineWidth, alpha)] {
                    context.setLineWidth(width)
                    context.setStrokeColor(colour.copy(alpha: a) ?? colour)
                    context.addPath(path)
                    context.strokePath()
                }
            }
        }
        _ = context.makeImage()
        return Date().timeIntervalSince(started)
    }
}
#endif
