import Foundation
import TrackexCore

/// Tap-to-day on the hub route tiles (payload v2): the day of the drawn segment nearest a tap, read from
/// the tiles in memory alone, so a large history needs no loaded tracks to open a day.
///
/// The tiles are those the map draws for the tap's zoom (`RouteTileGeometry.drawable`): the tile at the
/// zoom whose pixels match the screen, its z12 ancestor when that tile is saturated, or while it loads its
/// cached children and a cached ancestor up to two zooms up (`plan`). Rules as `MapHitTest`: nothing inside a
/// clip circle, the nearest segment within the tolerance, and of days equally near (within the tie slack) the newest.
public enum RouteTileHitTest {
    /// The tap tolerance in screen points (`GlowMapView.tapTolerancePoints`), which also gives the zoom:
    /// the map draws tiles at about one tile pixel per screen point.
    public static let tolerancePoints: Double = 22
    /// Web Mercator's equatorial circumference, metres (MapKit's projection).
    static let worldMetres = 2 * Double.pi * 6_378_137
    static let maxLatitude = 85.051_128_78
    /// Above this zoom a saturated tile is drawn from its ancestor here (`RouteTileGeometry`).
    static let saturatedFallbackZoom: Int32 = 12
    /// Zooms up a missing tile looks for a cached ancestor (`RouteTileGeometry`).
    static let placeholderLevels: Int32 = 2

    /// The day of the tile segment nearest `coordinate` within `toleranceMetres` (the tap tolerance at the
    /// current zoom), or nil when none is near, the tiles carry no days (v1) or the tap is in a clip circle.
    public static func day(
        at coordinate: Coordinate, toleranceMetres: Double, tiles cache: (RouteTileKey) -> RouteTile?,
        clipCircles: [ZoneCircle]
    ) -> LocalDay? {
        MapHitTest.choose(
            hits(at: coordinate, toleranceMetres: toleranceMetres, tiles: cache, clipCircles: clipCircles),
            toleranceMetres: toleranceMetres)
    }

    /// Each day with a drawn tile segment within `toleranceMetres` of `coordinate`, with the nearest distance in
    /// metres (so it compares with `MapHitTest.hits` of the locally drawn lines). Only what the renderer draws
    /// counts (#296): a stand-in ancestor only inside the quadrants it stands in for (`RouteTileDrawItem.clips`),
    /// every segment only outside the clip circles, and none whose only visit is of a day in `hiding`
    /// (`drawnVisits`). Per day the nearest only, so the work and the result are bounded by the tiles under the
    /// tap, whatever the history.
    static func hits(
        at coordinate: Coordinate, toleranceMetres: Double, tiles cache: (RouteTileKey) -> RouteTile?,
        clipCircles: [ZoneCircle], hiding: Set<LocalDay> = []
    ) -> [MapHitTest.Hit] {
        guard toleranceMetres > 0, coordinate.latitude.isFinite, coordinate.longitude.isFinite,
              !clipCircles.contains(where: { MapHitTest.distance(coordinate, $0.centre) < $0.radiusMetres })
        else { return [] }
        let latitude = min(maxLatitude, max(-maxLatitude, coordinate.latitude))
        let cosine = cos(latitude * .pi / 180)
        let metresPerPoint = toleranceMetres / tolerancePoints
        let zoom = self.zoom(metresPerPoint: metresPerPoint, latitude: latitude)
        let worldPixels = Double(Int64(1) << zoom) * RouteTilePayload.tilePixels
        let metresPerPixel = worldMetres * cosine / worldPixels
        let tolerance = toleranceMetres / metresPerPixel
        let radians = latitude * .pi / 180
        let wx = (coordinate.longitude + 180) / 360 * worldPixels
        let wy = (1 - log(tan(radians) + 1 / cos(radians)) / .pi) / 2 * worldPixels

        var nearest: [LocalDay: Double] = [:]
        for item in tiles(around: (wx, wy), tolerance: tolerance, zoom: zoom, cache: cache) where item.tile.hasDetail {
            let tile = item.tile
            // Tile pixels per pixel at `zoom`: a coarser tile has fewer.
            let scale = pow(2, Double(tile.key.z - zoom))
            let px = wx * scale - Double(tile.key.x) * RouteTilePayload.tilePixels
            let py = wy * scale - Double(tile.key.y) * RouteTilePayload.tilePixels
            let reach = tolerance * scale
            let areas = clipAreas(of: item, in: tile.key)
            let masks = circleMasks(clipCircles, tile: tile.key, near: (px, py), reach: reach)
            for index in 0..<tile.segmentCount {
                let s = tile.segment(index)
                let x1 = Double(s.x1), y1 = Double(s.y1), x2 = Double(s.x2), y2 = Double(s.y2)
                if max(x1, x2) < px - reach || min(x1, x2) > px + reach || max(y1, y2) < py - reach
                    || min(y1, y2) > py + reach { continue }
                guard let day = tile.day(index), drawnVisits(of: tile, index, hiding: hiding) != nil else { continue }
                var pixels = Double.infinity
                for area in areas {
                    guard let (a, b) = clip((x1, y1), (x2, y2), to: area) else { continue }
                    pixels = min(pixels, SegmentMask.distance(from: (px, py), toSegment: a, b, masks: masks) / scale)
                }
                if pixels <= tolerance { nearest[day] = min(nearest[day] ?? .infinity, pixels * metresPerPixel) }
            }
        }
        return nearest.map { MapHitTest.Hit(day: $0.key, metres: $0.value) }
    }

    /// The visits a segment is drawn with, nil when it is not drawn: one rule for the renderer, taps and the return
    /// control. The hub merges the same segment of every day into one that carries the newest day alone. When that day
    /// is in `hiding`, something else strokes its line, so its visit is taken off; the visits of earlier days exist only
    /// here and stay.
    static func drawnVisits(of tile: RouteTile, _ index: Int, hiding: Set<LocalDay>) -> Int? {
        let weight = tile.weight(index)
        guard !hiding.isEmpty, let day = tile.day(index), hiding.contains(day) else { return weight }
        return weight > 1 ? weight - 1 : nil
    }

    /// A rectangle in a tile's own pixels.
    private struct ClipRect {
        var x0: Double, y0: Double, x1: Double, y1: Double
    }

    /// The areas of `tile`'s own pixels an item draws: all of it, or the quadrants it stands in for.
    private static func clipAreas(of item: RouteTileDrawItem, in tile: RouteTileKey) -> [ClipRect] {
        let all = RouteTilePayload.tilePixels
        guard let clips = item.clips else { return [ClipRect(x0: -1, y0: -1, x1: all + 1, y1: all + 1)] }
        return clips.compactMap { clip in
            let levels = Int64(clip.z) - Int64(tile.z)
            guard levels >= 0 else { return nil }
            let size = all / Double(Int64(1) << levels)
            let x0 = (Double(clip.x) - Double(tile.x) * Double(Int64(1) << levels)) * size
            let y0 = (Double(clip.y) - Double(tile.y) * Double(Int64(1) << levels)) * size
            return ClipRect(x0: x0, y0: y0, x1: x0 + size, y1: y0 + size)
        }
    }

    /// The clip circles in `tile`'s pixels (each world copy), those that can touch a segment within `reach` of `point`.
    private static func circleMasks(
        _ circles: [ZoneCircle], tile: RouteTileKey, near point: (x: Double, y: Double), reach: Double
    ) -> [SegmentMask] {
        guard !circles.isEmpty else { return [] }
        let world = Double(Int64(1) << tile.z) * RouteTilePayload.tilePixels
        var masks: [SegmentMask] = []
        for circle in circles {
            let latitude = min(maxLatitude, max(-maxLatitude, circle.centre.latitude))
            let radians = latitude * .pi / 180
            let cx = (circle.centre.longitude + 180) / 360 * world - Double(tile.x) * RouteTilePayload.tilePixels
            let cy = (1 - log(tan(radians) + 1 / cos(radians)) / .pi) / 2 * world - Double(tile.y) * RouteTilePayload.tilePixels
            // As the renderer sizes it (`MapPointProjection.unitsPerMetre(across:)`): the scale at the
            // circle's poleward edge, with its safety margin, so the mask is never smaller than the zone.
            let edge = min(abs(circle.centre.latitude) + abs(circle.radiusMetres) / Contract.earthRadiusMetres * 180 / .pi, 89.999)
            let unitsPerMetre = world / (2 * .pi * Contract.earthRadiusMetres * max(cos(edge * .pi / 180), 1e-6)) * 1.0025
            let radius = circle.radiusMetres * unitsPerMetre
            for copy in [0.0, -world, world] where abs(cx + copy - point.x) < radius + reach + 1
                && abs(cy - point.y) < radius + reach + 1 {
                masks.append(SegmentMask(x: cx + copy, y: cy, radius: radius))
            }
        }
        return masks
    }

    /// The part of the segment `a`-`b` inside the rectangle, or nil when it misses it.
    private static func clip(
        _ a: (x: Double, y: Double), _ b: (x: Double, y: Double),
        to rect: ClipRect
    ) -> ((x: Double, y: Double), (x: Double, y: Double))? {
        let dx = b.x - a.x, dy = b.y - a.y
        var t0 = 0.0, t1 = 1.0
        for (p, q) in [(-dx, a.x - rect.x0), (dx, rect.x1 - a.x), (-dy, a.y - rect.y0), (dy, rect.y1 - a.y)] {
            if p == 0 {
                if q < 0 { return nil }
                continue
            }
            let t = q / p
            if p < 0 { t0 = max(t0, t) } else { t1 = min(t1, t) }
            if t0 > t1 { return nil }
        }
        return ((a.x + t0 * dx, a.y + t0 * dy), (a.x + t1 * dx, a.y + t1 * dy))
    }

    /// The tile zoom whose pixels are closest to one screen point of `metresPerPoint` at `latitude`.
    static func zoom(metresPerPoint: Double, latitude: Double) -> Int32 {
        let raw = log2(worldMetres * cos(latitude * .pi / 180) / (RouteTilePayload.tilePixels * metresPerPoint))
        guard raw.isFinite else { return RouteTileKey.maxZoom }
        return min(RouteTileKey.maxZoom, max(RouteTileKey.minZoom, Int32(raw.rounded())))
    }

    /// The tiles the map draws around world pixel `point` at `zoom`, each once.
    static func tiles(
        around point: (x: Double, y: Double), tolerance: Double, zoom: Int32, cache: (RouteTileKey) -> RouteTile?
    ) -> [RouteTileDrawItem] {
        let last = Double((Int64(1) << zoom) - 1)
        func index(_ v: Double) -> Int32 { Int32(min(last, max(0, (v / RouteTilePayload.tilePixels).rounded(.down)))) }
        let wanted = (index(point.y - tolerance)...index(point.y + tolerance)).flatMap { y in
            (index(point.x - tolerance)...index(point.x + tolerance)).compactMap { x in
                RouteTileKey(z: zoom, x: x, y: y)
            }
        }
        return plan(wanted, from: cache)
    }

    /// The tiles the renderer draws for `wanted` (`plan`), each once.
    static func drawable(_ wanted: [RouteTileKey], from cache: (RouteTileKey) -> RouteTile?) -> [RouteTile] {
        plan(wanted, from: cache).map(\.tile)
    }

    /// What to draw for `wanted`, each tile once (M2, after Tesatlas). A tile in memory is drawn (it stays
    /// there, the last good drawing, while the store revalidates it), or its z12 ancestor when it is saturated.
    /// A missing tile is drawn from its finer children in memory (the last drawing after a zoom out), and the
    /// quadrants no child covers from the nearest ancestor in memory up to `placeholderLevels` zooms up,
    /// clipped to those quadrants so its ink does not double a child's. Nothing is drawn where none is cached.
    static func plan(_ wanted: [RouteTileKey], from cache: (RouteTileKey) -> RouteTile?) -> [RouteTileDrawItem] {
        var order: [RouteTileKey] = []
        var clips: [RouteTileKey: [RouteTileKey]?] = [:]
        func add(_ tile: RouteTile, clip: RouteTileKey?, _ tiles: inout [RouteTileKey: RouteTile]) {
            if tiles[tile.key] == nil {
                tiles[tile.key] = tile
                order.append(tile.key)
                clips[tile.key] = clip.map { [$0] }
                return
            }
            // Unclipped anywhere wins; otherwise the clips add up.
            guard let existing = clips[tile.key], var list = existing else { return }
            guard let clip else { return clips[tile.key] = .some(nil) }
            list.append(clip)
            clips[tile.key] = .some(list)
        }
        var tiles: [RouteTileKey: RouteTile] = [:]
        for key in wanted {
            if let (tile, standIn) = exact(key, cache) {
                // A saturated tile's z12 ancestor stands in for it only inside the saturated tile's own area, so
                // it does not ink over a detailed sibling next to it (#299).
                add(tile, clip: standIn ? key : nil, &tiles)
                continue
            }
            var uncovered: [RouteTileKey] = []
            for child in key.children {
                if let (tile, standIn) = exact(child, cache) {
                    add(tile, clip: standIn ? child : nil, &tiles)
                } else {
                    uncovered.append(child)
                }
            }
            // At the finest zoom a tile has no children: the ancestor stands in for all of it.
            let children = key.children
            guard uncovered.count > 0 || children.isEmpty, let ancestor = cachedAncestor(of: key, cache) else { continue }
            if uncovered.count == children.count {
                add(ancestor, clip: key, &tiles)
            } else {
                for child in uncovered { add(ancestor, clip: child, &tiles) }
            }
        }
        return order.compactMap { key in
            tiles[key].map { RouteTileDrawItem(tile: $0, clips: clips[key] ?? nil) }
        }
    }

    /// `key` in memory, or its z12 ancestor when `key` is saturated and that ancestor is in memory.
    /// `standIn` is true for the ancestor, which the caller clips to `key`'s footprint.
    private static func exact(_ key: RouteTileKey, _ cache: (RouteTileKey) -> RouteTile?) -> (RouteTile, standIn: Bool)? {
        guard let tile = cache(key) else { return nil }
        if tile.isSaturated, key.z > saturatedFallbackZoom,
           let coarse = key.ancestor(levels: key.z - saturatedFallbackZoom), let coarseTile = cache(coarse) {
            return (coarseTile, true)
        }
        return (tile, false)
    }

    private static func cachedAncestor(of key: RouteTileKey, _ cache: (RouteTileKey) -> RouteTile?) -> RouteTile? {
        for level in 1...placeholderLevels {
            if let ancestor = key.ancestor(levels: level), let tile = cache(ancestor) { return tile }
        }
        return nil
    }
}

/// One tile to draw: unclipped (`clips` nil), or only inside the areas of `clips` (an ancestor standing in
/// for tiles that are not loaded yet).
struct RouteTileDrawItem: Equatable {
    var tile: RouteTile
    var clips: [RouteTileKey]?
}
