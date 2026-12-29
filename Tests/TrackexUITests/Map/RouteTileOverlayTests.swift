#if os(iOS) || os(macOS)
import CoreGraphics
import Foundation
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

/// The tile renderer's stroke grouping, draw budget, placeholders and prefetch (9C, 9F).
@Suite struct RouteTileOverlayTests {
    private func plainTile(_ key: RouteTileKey, _ segments: [[Int16]]) -> RouteTile {
        RouteTile(key: key, segments: RouteTileSegment.bytes(segments.map { RouteTileSegment(x1: $0[0], y1: $0[1], x2: $0[2], y2: $0[3]) }))
    }

    private func paths(_ tile: RouteTile, byBand: Bool = true, budget: Int = .max) -> ([RouteTileStroke: [CGMutablePath]], Int) {
        let rect = RouteTileGeometry.mapRect(tile.key)
        var left = budget
        let result = RouteTileGeometry.paths(of: tile, within: rect, origin: rect.origin, byBand: byBand, budget: &left)
        return (result, left)
    }

    private func elements(_ path: CGPath) -> [CGPathElementType] {
        var result: [CGPathElementType] = []
        path.applyWithBlock { result.append($0.pointee.type) }
        return result
    }

    @Test func speedBinsMapToTheFiveSpeedBands() {
        // B4: a bin's speed lands in the band of `TrackexRoute.band(for:)` away from the edges (7, 15, 35 and
        // 90 km/h: 1.94, 4.17, 9.72 and 25 m/s).
        for (speed, band) in [(0.3, 0), (1.4, 0), (3.0, 1), (6.0, 2), (8.0, 2), (13.0, 3), (20.0, 3), (33.0, 4), (90.0, 4)] {
            #expect(RouteTileGeometry.band(ofBin: RouteTilePayload.speedBin(metresPerSecond: speed)) == band, "\(speed) m/s")
        }
        #expect(RouteTileGeometry.band(ofBin: nil) == nil)
    }

    @Test func weightsSetTheVisitsOfEachStroke() {
        // Review input (9F): every tile segment was drawn at one visit, so tile mode lost visit brightness.
        let key = RouteTileKey(z: 10, x: 5, y: 7)!
        let walk = RouteTilePayload.speedBin(metresPerSecond: 1.4)!
        let drive = RouteTilePayload.speedBin(metresPerSecond: 20)!
        let tile = RouteTileFixture.detail(key, days: ["2026-06-14"], [
            [10, 10, 20, 20, 0, walk, 1], [30, 30, 40, 40, 0, walk, 2], [50, 50, 60, 60, 0, drive, 200],
            [70, 70, 80, 80, 0, 255, 3], [90, 90, 95, 95, 0, walk, 3], [96, 96, 99, 99, 0, walk, 5]
        ])
        let (split, _) = paths(tile)
        // M5: visits are quantised to the buckets 1, 2-3, 4-9 and 10+.
        #expect(Set(split.keys) == [
            RouteTileStroke(band: 0, bucket: 0), RouteTileStroke(band: 0, bucket: 1), RouteTileStroke(band: 0, bucket: 2),
            RouteTileStroke(band: 3, bucket: 3), RouteTileStroke(band: nil, bucket: 1)
        ])
        #expect(split[RouteTileStroke(band: 0, bucket: 1)]?.count == 1, "weights 2 and 3 share a stroke")
        #expect(RouteTileStroke(band: 0, bucket: 1).alpha > RouteTileStroke(band: 0, bucket: 0).alpha)
        // Without the split, and for a v1 tile, one glow stroke at one visit.
        #expect(Array(paths(tile, byBand: false).0.keys) == [RouteTileStroke(band: nil, bucket: 0)])
        #expect(Array(paths(plainTile(key, [[10, 10, 20, 20]])).0.keys) == [RouteTileStroke(band: nil, bucket: 0)])
    }

    @Test func everySegmentIsItsOwnSubpath() {
        // 20M bench: chaining touching segments into polylines made a z16 tile of GPS noise take minutes to
        // stroke; separate two-point subpaths with butt caps keep it bounded.
        let key = RouteTileKey(z: 10, x: 5, y: 7)!
        let tile = plainTile(key, [[10, 10, 20, 10], [20, 10, 30, 12], [100, 100, 110, 100]])
        let path = RouteTileGeometry.path(of: tile, within: RouteTileGeometry.mapRect(key), padding: 0,
                                          origin: RouteTileGeometry.mapRect(key).origin)
        #expect(elements(path) == [.moveToPoint, .addLineToPoint, .moveToPoint, .addLineToPoint, .moveToPoint, .addLineToPoint])
    }

    @Test func aDrawStopsAtItsSegmentBudget() {
        let key = RouteTileKey(z: 10, x: 5, y: 7)!
        let tile = plainTile(key, (0..<10).map { i in [Int16(i * 20), 0, Int16(i * 20 + 5), 0] })
        let (limited, left) = paths(tile, budget: 4)
        #expect(left == 0)
        #expect(limited.values.first!.flatMap(elements).filter { $0 == .addLineToPoint }.count == 4)
        let (all, rest) = paths(tile, budget: 100)
        #expect(rest == 90)
        // A share that is exactly the tile's segments is a complete draw, and one of nothing strokes nothing.
        let (exact, none) = paths(tile, budget: 10)
        #expect(none == 0)
        #expect(exact.values.first!.flatMap(elements) == all.values.first!.flatMap(elements))
        #expect(paths(tile, budget: 0).0.isEmpty)
        #expect(all.values.first!.flatMap(elements).filter { $0 == .addLineToPoint }.count == 10)
        #expect(RouteTileGeometry.maxSegmentsPerDraw >= RouteTilePayload.segmentBudget)
    }

    @Test func aMissingTileWithoutAnAncestorIsDrawnFromItsCachedChildren() {
        // Zooming out: the four children on screen stay drawn until the parent arrives (last good drawing).
        let key = RouteTileKey(z: 10, x: 5, y: 7)!
        var cache: [RouteTileKey: RouteTile] = [:]
        for child in key.children { cache[child] = plainTile(child, [[1, 1, 2, 2]]) }
        let pixels = RouteTileGeometry.tilePixels
        let centre = (x: (Double(key.x) + 0.5) * pixels, y: (Double(key.y) + 0.5) * pixels)
        func hittableKeys() -> Set<RouteTileKey> {
            let tiles = RouteTileHitTest.tiles(around: centre, tolerance: 0, zoom: key.z, cache: { cache[$0] })
            return Set(tiles.map(\.tile.key))
        }
        #expect(Set(RouteTileGeometry.drawable([key], from: { cache[$0] }).map(\.key)) == Set(key.children))
        #expect(hittableKeys() == Set(key.children))
        // M2: three of four are still drawn (the last drawing there); without an ancestor the fourth stays empty.
        cache[key.children[0]] = nil
        #expect(Set(RouteTileGeometry.drawable([key], from: { cache[$0] }).map(\.key)) == Set(key.children.dropFirst()))
        #expect(hittableKeys() == Set(key.children.dropFirst()))
        // M2: finer children win over an ancestor, which fills only the quadrant no child covers.
        let parent = key.ancestor(levels: 1)!
        cache[parent] = plainTile(parent, [[1, 1, 2, 2]])
        let plan = RouteTileHitTest.plan([key], from: { cache[$0] })
        #expect(plan.map(\.tile.key) == Array(key.children.dropFirst()) + [parent])
        #expect(plan.last?.clips == [key.children[0]])
        cache[key.children[0]] = plainTile(key.children[0], [[1, 1, 2, 2]])
        #expect(Set(RouteTileGeometry.drawable([key], from: { cache[$0] }).map(\.key)) == Set(key.children))
    }

    @Test func parentsOfWantedTilesArePrefetched() {
        let a = RouteTileKey(z: 12, x: 10, y: 10)!, b = RouteTileKey(z: 12, x: 11, y: 10)!
        let parent = a.ancestor(levels: 1)!
        #expect(b.ancestor(levels: 1) == parent)
        #expect(RouteTileGeometry.toLoad([a, b], from: { _ in nil }) == [parent, a, b])
        // A parent already in memory is not asked for again.
        let cached = plainTile(parent, [[1, 1, 2, 2]])
        #expect(RouteTileGeometry.toLoad([a, b], from: { $0 == parent ? cached : nil }) == [a, b])
    }

    @Test func strokesComeInBoundedBatches() {
        // 20M bench: one path per stroke held a thousand days of one commute, and a tile took seconds.
        let key = RouteTileKey(z: 10, x: 5, y: 7)!
        let count = RouteTileGeometry.maxSegmentsPerPath * 2 + 1
        let tile = plainTile(key, (0..<count).map { i in [Int16(i % 500), 3, Int16(i % 500 + 1), 3] })
        let batches = paths(tile).0[RouteTileStroke(band: nil, bucket: 0)] ?? []
        #expect(batches.count == 3)
        #expect(batches.map { elements($0).count / 2 } == [RouteTileGeometry.maxSegmentsPerPath, RouteTileGeometry.maxSegmentsPerPath, 1])
    }

    @Test func aDenseTileStrokesWithinTheDrawBudgetTime() throws {
        // A tile at the hub's whole segment budget, short segments inside the tile, drawn by the renderer itself
        // (butt caps, bevel joins, halo layer and cores): bounded on the Mac; the device figure is in
        // docs/perf/v11-bench.md.
        let key = RouteTileKey(z: 13, x: 4_096, y: 2_048)!
        var seed: UInt64 = 7
        func next(below limit: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            return Int(seed >> 40) % limit
        }
        var segments: [[Int]] = []
        for _ in 0..<RouteTilePayload.segmentBudget {
            // Both ends inside 0..<512.
            let x = next(below: 509), y = next(below: 510)
            segments.append([x, y, x + 3, y + 2, 0, 90, 1 + next(below: 4)])
        }
        let tile = RouteTileFixture.detail(key, days: ["2026-06-14"], segments)
        let rect = RouteTileGeometry.mapRect(key)
        var budget = RouteTileGeometry.maxSegmentsPerDraw
        let drawn = RouteTileGeometry.paths(of: tile, within: rect, origin: rect.origin, byBand: true, budget: &budget)
        let lines = drawn.values.joined().reduce(0) { $0 + elements($1).filter { $0 == .addLineToPoint }.count }
        try #require(lines == RouteTilePayload.segmentBudget, "every segment reaches the paths")
        let side = 512
        let context = try #require(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let zoomScale = Double(side) / rect.width
        context.scaleBy(x: CGFloat(zoomScale), y: CGFloat(zoomScale))
        context.translateBy(x: -rect.minX, y: -rect.minY)
        let renderer = RouteTileOverlayRenderer(overlay: RouteTileOverlay(), tiles: OneTile(tile: tile))
        defer { renderer.stopLoading() }
        renderer.invalidationHook.withLock { $0 = { _ in } }
        renderer.show(enabled: true, clipCircles: [], revision: 1)
        let started = Date()
        renderer.draw(rect, zoomScale: MKZoomScale(zoomScale), in: context)
        _ = context.makeImage()
        let seconds = Date().timeIntervalSince(started)
        // Generous on a shared, loaded Mac: the point is the order of magnitude, not the device figure.
        #expect(seconds < 2, "\(seconds) s")
    }
}

/// Holds one tile in memory and never loads another.
private final class OneTile: RouteTileProviding {
    let tile: RouteTile
    init(tile: RouteTile) { self.tile = tile }
    func cachedTile(_ key: RouteTileKey) -> RouteTile? { key == tile.key ? tile : nil }
    func load(_ keys: [RouteTileKey]) async -> [RouteTileKey] { [] }
    func refresh() async -> RouteTileRefresh { RouteTileRefresh(tilesAllowed: true, pending: []) }
    func trimMemory() {}
}
#endif
