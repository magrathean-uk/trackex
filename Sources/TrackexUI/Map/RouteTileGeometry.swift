#if os(iOS) || os(macOS)
import MapKit
import Synchronization
import TrackexCore

/// Web Mercator tile geometry in MapKit map points (the world is 2^28 points wide).
enum RouteTileGeometry {
    static let tilePixels: Double = RouteTilePayload.tilePixels
    /// Above this zoom a tile the hub filled to its segment budget is drawn from its ancestor here
    /// (level 1 geometry): near home a thousand days of one commute fill a z13 tile, and the budget
    /// then leaves lighter routes out, while the z12 tile still holds every segment.
    static let saturatedFallbackZoom = RouteTileHitTest.saturatedFallbackZoom
    /// Zooms up a missing tile looks for a cached ancestor to show meanwhile; further up the pixel
    /// rounding shows as steps.
    static let placeholderLevels = RouteTileHitTest.placeholderLevels
    /// Most tiles one draw call asks for.
    static let maxTilesPerDraw = 64
    /// Most segments one draw call strokes (9C): with butt caps a dense tile of the hub's whole budget
    /// strokes in a fraction of this, so the cap only bounds a pile of placeholders and saturated tiles.
    /// Each draw starts with a fresh budget. Segments past the cap are omitted.
    static let maxSegmentsPerDraw = 120_000

    static var worldMapPoints: Double { MKMapRect.world.size.width }

    /// The hub zoom whose 512-pixel tiles are shown closest to one pixel per screen point.
    static func dataZoom(for zoomScale: MKZoomScale) -> Int32 {
        guard zoomScale > 0 else { return RouteTileKey.maxZoom }
        let raw = log2(Double(zoomScale) * worldMapPoints / tilePixels)
        guard raw.isFinite else { return RouteTileKey.maxZoom }
        return min(RouteTileKey.maxZoom, max(RouteTileKey.minZoom, Int32(raw.rounded())))
    }

    static func tileSpan(zoom: Int32) -> Double { worldMapPoints / Double(Int64(1) << zoom) }

    static func mapRect(_ key: RouteTileKey) -> MKMapRect {
        let span = tileSpan(zoom: key.z)
        return MKMapRect(x: Double(key.x) * span, y: Double(key.y) * span, width: span, height: span)
    }

    /// The tiles at `zoom` that meet `mapRect`, row by row; empty when that is more than `maxTilesPerDraw`.
    static func keys(in mapRect: MKMapRect, zoom: Int32) -> [RouteTileKey] {
        let span = tileSpan(zoom: zoom)
        let last = Double((Int64(1) << zoom) - 1)
        func index(_ value: Double) -> Int32 { Int32(min(last, max(0, (value / span).rounded(.down)))) }
        let minX = index(mapRect.minX), maxX = index(mapRect.maxX - 1)
        let minY = index(mapRect.minY), maxY = index(mapRect.maxY - 1)
        guard minX <= maxX, minY <= maxY,
              Int(maxX - minX + 1) * Int(maxY - minY + 1) <= maxTilesPerDraw else { return [] }
        return (minY...maxY).flatMap { y in (minX...maxX).compactMap { x in RouteTileKey(z: zoom, x: x, y: y) } }
    }

    /// The tiles at `zoom` that meet `mapRect`, or when that is more than `maxTilesPerDraw` the tiles of the finest
    /// zoom below it that fit, so a draw spanning many tiles shows coarser ink where the budget ends, not nothing
    /// (#299). The work and memory of a draw stay bounded: at most `maxTilesPerDraw` keys, `maxSegmentsPerDraw`
    /// segments, and `maxTilesPerDraw` tiles' path batches alive at once.
    static func coveringKeys(in mapRect: MKMapRect, zoom: Int32) -> [RouteTileKey] {
        var level = zoom
        while level >= RouteTileKey.minZoom {
            let keys = keys(in: mapRect, zoom: level)
            if !keys.isEmpty { return keys }
            level -= 1
        }
        return []
    }

    /// How many segments each drawn tile may stroke when `counts` (segments per tile, in draw order) together
    /// exceed `budget`: an even share, with what a small tile does not use handed to the larger ones (water-filling),
    /// so the budget runs out in every dense tile alike and a tile late in the order is never left with nothing
    /// while an early one takes it all (#299). Deterministic, so repeated draws of one area match. Within the
    /// budget every tile gets all its segments.
    static func shares(counts: [Int], budget: Int) -> [Int] {
        guard counts.reduce(0, +) > budget else { return counts }
        var shares = Array(repeating: 0, count: counts.count)
        var remaining = budget
        var left = counts.count
        for index in counts.indices.sorted(by: { counts[$0] != counts[$1] ? counts[$0] < counts[$1] : $0 < $1 }) {
            let share = min(counts[index], remaining / max(left, 1))
            shares[index] = share
            remaining -= share
            left -= 1
        }
        return shares
    }

    /// The tiles to draw for `wanted`: each wanted tile in memory (or its z12 ancestor when it is
    /// saturated), and for a missing one its nearest cached ancestor or, without one, its four children
    /// when all are cached (the last good drawing after zooming out), each tile once.
    static func drawable(_ wanted: [RouteTileKey], from cache: (RouteTileKey) -> RouteTile?) -> [RouteTile] {
        RouteTileHitTest.drawable(wanted, from: cache)
    }

    /// The keys to load for `wanted`: each wanted tile, plus the z12 ancestor of a saturated one, then the
    /// parents of the wanted tiles not in memory (prefetch: a quarter as many, and the placeholder for
    /// the next zoom in or out).
    static func toLoad(_ wanted: [RouteTileKey], from cache: (RouteTileKey) -> RouteTile?) -> [RouteTileKey] {
        var parents: [RouteTileKey] = []
        var seen = Set(wanted)
        for key in wanted {
            if let parent = key.ancestor(levels: 1), cache(parent) == nil, seen.insert(parent).inserted {
                parents.append(parent)
            }
        }
        return parents + wanted + wanted.compactMap { key in
            guard key.z > saturatedFallbackZoom, cache(key)?.isSaturated == true else { return nil }
            return key.ancestor(levels: key.z - saturatedFallbackZoom)
        }
    }

    /// Whether a tile arriving at `key` can change what is drawn at data zoom `zoom` (M2): a tile of that zoom,
    /// the z12 stand-in for saturated tiles, an ancestor up to `placeholderLevels` up over a tile of `zoom` not in
    /// memory, or a child whose parent at `zoom` is not in memory. A prefetched tile of another zoom repaints
    /// nothing; without a zoom yet, everything counts.
    static func changesDrawing(_ key: RouteTileKey, atZoom zoom: Int32?, cache: (RouteTileKey) -> RouteTile?) -> Bool {
        guard let zoom, key.z != zoom, key.z != saturatedFallbackZoom else { return true }
        if key.z == zoom + 1 { return key.ancestor(levels: 1).map { cache($0) == nil } ?? true }
        guard key.z < zoom, zoom - key.z <= placeholderLevels else { return false }
        var level = [key]
        for _ in 0..<(zoom - key.z) { level = level.flatMap(\.children) }
        return level.contains { cache($0) == nil }
    }

    /// The segments of `tile` that reach `mapRect` (padded by `padding` map points), as one path in map
    /// points relative to `origin`. Culling happens in tile pixels, so a z12 tile drawn at z16 walks
    /// its segments once per draw tile without building points it does not need.
    static func path(of tile: RouteTile, within mapRect: MKMapRect, padding: Double, origin: MKMapPoint) -> CGMutablePath {
        var budget = Int.max
        let merged = CGMutablePath()
        let batches = paths(of: tile, within: mapRect.insetBy(dx: -padding, dy: -padding), origin: origin, byBand: false, budget: &budget)
        for batch in batches[RouteTileStroke(band: nil, bucket: 0)] ?? [] { merged.addPath(batch) }
        return merged
    }

    /// Most segments in one stroked path (9C, M5). Quartz fills a stroke with every outline edge of the path
    /// live on a scanline, so on the 20M bench (no merging of repeats) a thousand days of one commute stacked in
    /// one path cost seconds a tile, and batches of 8 bounded that. With repeats merged into weights (payload v2)
    /// a path holds few stacked segments, and the map smoothness bench (docs/perf/map-smooth-bench.md) measured
    /// fewer, larger paths as cheaper; `defaultSegmentsPerPath` is its pick. The bench sets other values here.
    static let segmentsPerPath = Atomic<Int>(defaultSegmentsPerPath)
    static let defaultSegmentsPerPath = 512
    static var maxSegmentsPerPath: Int { segmentsPerPath.load(ordering: .relaxed) }

    /// The speed band (`TrackexRoute.band(for:)`) of a payload v2 speed bin's speed, nil without a speed.
    static func band(ofBin bin: Int?) -> Int? {
        guard let bin, let speed = RouteTilePayload.speed(ofBin: bin) else { return nil }
        return TrackexRoute.band(for: speed)?.rawValue
    }

    /// The colour of a speed band: its stop on the speed ramp, or the glow colour without one.
    static func colour(band: Int?) -> CGColor {
        guard let band, TrackexRoute.speedStops.indices.contains(band) else { return TrackexRoute.glow }
        return TrackexRoute.speedStops[band]
    }
}
#endif
