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
        guard toleranceMetres > 0, coordinate.latitude.isFinite, coordinate.longitude.isFinite,
              !clipCircles.contains(where: { MapHitTest.distance(coordinate, $0.centre) < $0.radiusMetres })
        else { return nil }
        let latitude = min(maxLatitude, max(-maxLatitude, coordinate.latitude))
        let cosine = cos(latitude * .pi / 180)
        let metresPerPoint = toleranceMetres / tolerancePoints
        let zoom = self.zoom(metresPerPoint: metresPerPoint, latitude: latitude)
        let worldPixels = Double(Int64(1) << zoom) * RouteTilePayload.tilePixels
        let metresPerPixel = worldMetres * cosine / worldPixels
        let tolerance = toleranceMetres / metresPerPixel
        let slack = MapHitTest.tieSlackMetres(toleranceMetres: toleranceMetres) / metresPerPixel
        let radians = latitude * .pi / 180
        let wx = (coordinate.longitude + 180) / 360 * worldPixels
        let wy = (1 - log(tan(radians) + 1 / cos(radians)) / .pi) / 2 * worldPixels

        var nearest: [(day: LocalDay, pixels: Double)] = []
        for tile in tiles(around: (wx, wy), tolerance: tolerance, zoom: zoom, cache: cache) where tile.hasDetail {
            // Tile pixels per pixel at `zoom`: a coarser tile has fewer.
            let scale = pow(2, Double(tile.key.z - zoom))
            let px = wx * scale - Double(tile.key.x) * RouteTilePayload.tilePixels
            let py = wy * scale - Double(tile.key.y) * RouteTilePayload.tilePixels
            let reach = tolerance * scale
            for index in 0..<tile.segmentCount {
                let s = tile.segment(index)
                let x1 = Double(s.x1), y1 = Double(s.y1), x2 = Double(s.x2), y2 = Double(s.y2)
                if max(x1, x2) < px - reach || min(x1, x2) > px + reach || max(y1, y2) < py - reach
                    || min(y1, y2) > py + reach { continue }
                let pixels = distance(from: (px, py), to: (x1, y1), (x2, y2)) / scale
                if pixels <= tolerance, let day = tile.day(index) { nearest.append((day, pixels)) }
            }
        }
        guard let best = nearest.map(\.pixels).min() else { return nil }
        return nearest.filter { $0.pixels <= best + slack }.map(\.day).max()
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
    ) -> [RouteTile] {
        let last = Double((Int64(1) << zoom) - 1)
        func index(_ v: Double) -> Int32 { Int32(min(last, max(0, (v / RouteTilePayload.tilePixels).rounded(.down)))) }
        let wanted = (index(point.y - tolerance)...index(point.y + tolerance)).flatMap { y in
            (index(point.x - tolerance)...index(point.x + tolerance)).compactMap { x in
                RouteTileKey(z: zoom, x: x, y: y)
            }
        }
        return drawable(wanted, from: cache)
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
            if let tile = exact(key, cache) {
                add(tile, clip: nil, &tiles)
                continue
            }
            var uncovered: [RouteTileKey] = []
            for child in key.children {
                if let tile = exact(child, cache) { add(tile, clip: nil, &tiles) } else { uncovered.append(child) }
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
    private static func exact(_ key: RouteTileKey, _ cache: (RouteTileKey) -> RouteTile?) -> RouteTile? {
        guard let tile = cache(key) else { return nil }
        if tile.isSaturated, key.z > saturatedFallbackZoom,
           let coarse = key.ancestor(levels: key.z - saturatedFallbackZoom), let coarseTile = cache(coarse) {
            return coarseTile
        }
        return tile
    }

    private static func cachedAncestor(of key: RouteTileKey, _ cache: (RouteTileKey) -> RouteTile?) -> RouteTile? {
        for level in 1...placeholderLevels {
            if let ancestor = key.ancestor(levels: level), let tile = cache(ancestor) { return tile }
        }
        return nil
    }

    private static func distance(
        from p: (x: Double, y: Double), to a: (x: Double, y: Double), _ b: (x: Double, y: Double)
    ) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        let t = lengthSquared > 0 ? min(1, max(0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSquared)) : 0
        let x = a.x + t * dx - p.x, y = a.y + t * dy - p.y
        return (x * x + y * y).squareRoot()
    }
}

/// One tile to draw: unclipped (`clips` nil), or only inside the areas of `clips` (an ancestor standing in
/// for tiles that are not loaded yet).
struct RouteTileDrawItem: Equatable {
    var tile: RouteTile
    var clips: [RouteTileKey]?
}
