#if os(macOS)
import CoreGraphics
import Foundation
import MapKit
import Synchronization
import Testing
import TrackexCore
@testable import TrackexUI

/// Checks of what the map and tile benchmarks measure. Synthetic data only; no timing claims.
@Suite struct MapBenchValidationTests {
    // MARK: Synthetic tiles

    private static let tileX = 29_000, tileY = 40_000
    private static let key = RouteTileKey(z: 16, x: Int32(tileX), y: Int32(tileY))!

    /// The position of pixel (`x`, `y`) of the test tile.
    private func at(_ x: Double, _ y: Double) -> Coordinate {
        let world = Double(1 << 16)
        let longitude = (Double(Self.tileX) + x / 512) / world * 360 - 180
        let latitude = atan(sinh(.pi * (1 - 2 * (Double(Self.tileY) + y / 512) / world))) * 180 / .pi
        return Coordinate(latitude: latitude, longitude: longitude)
    }

    /// The test tile of `lines`; `day` 1 is the newer of the two days.
    private func built(_ lines: [SyntheticWorld.Line]) async -> RouteTile? {
        let days = [LocalDay(year: 2026, month: 1, day: 1)!, LocalDay(year: 2026, month: 1, day: 2)!]
        let summary = RouteTileSummary(
            revision: "test", days: days, vertices: 2, bounds: .init(west: -21, south: -41, east: -19, north: -39), points: 2)
        let tiles = SyntheticTiles(lines: lines, days: days, summary: summary)
        _ = await tiles.load([Self.key])
        return tiles.cachedTile(Self.key)
    }

    // MARK: Blank draws

    // MARK: Phase state

    // MARK: Memory

    // MARK: Tile drawing

    /// A horizontal segment across the middle of a tile of zoom `z`, one visit at walking speed.
    private func line(z: Int32, v1: Bool = false) throws -> RouteTile {
        let key = try #require(RouteTileKey(z: z, x: 1, y: 1))
        let plain = RouteTileSegment.bytes([RouteTileSegment(x1: 100, y1: 256, x2: 400, y2: 256)])
        if v1 { return RouteTile(key: key, segments: plain) }
        let walk = try #require(RouteTilePayload.speedBin(metresPerSecond: 1.4))
        return RouteTile(key: key, segments: plain + Data([0xFF, 0xFF, UInt8(walk), 1]), days: [], stride: 12)
    }

    private func pixel(_ context: CGContext, x: Int, y: Int) throws -> [Int] {
        let data = try #require(context.data).bindMemory(to: UInt8.self, capacity: context.bytesPerRow * context.height)
        return (0..<4).map { Int(data[y * context.bytesPerRow + x * 4 + $0]) }
    }

    /// Tile zooms 9, 11 and 13 are shown at MapKit zooms 10, 12 and 14: overview (1.5 pt, no halo), region (2 pt,
    /// 5 pt halo) and city (2.5 pt, 7.5 pt halo), at two pixels a point. One visit has core alpha 0.6, and its halo
    /// shows at 0.6 * 0.4 under it with normal blending.
    @Test func tilesDrawWithTheMapsWidthsAlphaAndHalo() throws {
        for (z, rows, alpha) in [(Int32(9), 3...4, 153), (11, 10...11, 177), (13, 15...16, 177)] {
            let context = try BenchTileDraw.draw(line(z: z)).context
            let inked = try (0..<BenchTileDraw.side).filter { try pixel(context, x: 512, y: $0)[3] > 0 }
            #expect(rows.contains(inked.count), "z\(z): \(inked.count) rows")
            let centre = try pixel(context, x: 512, y: 512)[3]
            #expect(abs(centre - alpha) <= 3, "z\(z): alpha \(centre)")
        }
    }

    @Test func aFasterBandIsDrawnOverASlowerOne() throws {
        let key = try #require(RouteTileKey(z: 9, x: 1, y: 1))
        let segments = RouteTileSegment.bytes([
            RouteTileSegment(x1: 256, y1: 100, x2: 256, y2: 400), RouteTileSegment(x1: 100, y1: 256, x2: 400, y2: 256)
        ])
        var data = Data()
        for (index, speed) in [33.0, 1.4].enumerated() {
            let bin = try #require(RouteTilePayload.speedBin(metresPerSecond: speed))
            data += segments.subdata(in: index * 8..<(index + 1) * 8) + Data([0xFF, 0xFF, UInt8(bin), 200])
        }
        let context = try BenchTileDraw.draw(RouteTile(key: key, segments: data, days: [], stride: 12)).context
        // Ten or more visits are opaque: the crossing shows the fast band's colour alone (0xD8, 0xF4, 0x7B).
        let crossing = try pixel(context, x: 512, y: 512)
        #expect(abs(crossing[0] - 0xD8) <= 3 && abs(crossing[1] - 0xF4) <= 3 && abs(crossing[2] - 0x7B) <= 3, "\(crossing)")
    }
}
#endif
