// Source: teslatlas-service (app/Tesatlas/Features/Trips/TesatlasVectorRouteOverlay.swift), AGPL-3.0-only.
// VectorRouteTileGeometry (zoom choice, tile spans, tiles in a map rect), strokeTile (segments culled in
// tile pixels and mapped to drawing space from two corners) and the cached-ancestor placeholder; without
// the batch fetcher, watchdogs, retained tiles, warmers and diagnostics.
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
    /// Past it the rest of that draw is skipped and the next draw of the area completes it.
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

    /// The tiles to draw for `wanted`: each wanted tile in memory (or its z12 ancestor when it is
    /// saturated), and for a missing one its nearest cached ancestor or, without one, its four children
    /// when all are cached (the last good drawing after zooming out), each tile once.
    static func drawable(_ wanted: [RouteTileKey], from cache: (RouteTileKey) -> RouteTile?) -> [RouteTile] {
        var seen = Set<RouteTileKey>()
        var result: [RouteTile] = []
        func add(_ tile: RouteTile) { if seen.insert(tile.key).inserted { result.append(tile) } }
        for key in wanted {
            if let tile = cache(key) {
                if tile.isSaturated, key.z > saturatedFallbackZoom,
                   let coarse = key.ancestor(levels: key.z - saturatedFallbackZoom), let coarseTile = cache(coarse) {
                    add(coarseTile)
                } else {
                    add(tile)
                }
                continue
            }
            var placed = false
            for level in 1...placeholderLevels {
                if let ancestor = key.ancestor(levels: level), let tile = cache(ancestor) {
                    add(tile)
                    placed = true
                    break
                }
            }
            if !placed {
                let children = key.children.compactMap(cache)
                if children.count == 4 { children.forEach(add) }
            }
        }
        return result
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

    /// The segments of `tile` that reach `mapRect` (padded by `padding` map points), as one path in map
    /// points relative to `origin`. Culling happens in tile pixels, so a z12 tile drawn at z16 walks
    /// its segments once per draw tile without building points it does not need.
    static func path(of tile: RouteTile, within mapRect: MKMapRect, padding: Double, origin: MKMapPoint) -> CGMutablePath {
        var budget = Int.max
        let merged = CGMutablePath()
        let batches = paths(of: tile, within: mapRect.insetBy(dx: -padding, dy: -padding), origin: origin, byBand: false, budget: &budget)
        for batch in batches[RouteTileStroke(band: nil, visits: 1)] ?? [] { merged.addPath(batch) }
        return merged
    }

    /// Most segments in one stroked path (9C): Quartz fills a stroke with every outline edge of the path
    /// live on a scanline, so a thousand days of one commute stacked in one path cost seconds a tile on the
    /// 20M bench; strokes of a bounded batch keep that per-scanline work bounded.
    static let maxSegmentsPerPath = 8

    /// As `path` (with `mapRect` already padded), split by stroke (speed band and visits, from the payload v2
    /// speed bin and weight) when
    /// `byBand`; band nil is no speed, drawn in the glow colour. At most `budget` segments are added, and
    /// `budget` is reduced by those added. Every segment is its own two-point subpath, and each stroke's
    /// segments come in paths of at most `maxSegmentsPerPath`, stroked one by one.
    static func paths(
        of tile: RouteTile, within mapRect: MKMapRect, origin: MKMapPoint, byBand: Bool, budget: inout Int
    ) -> [RouteTileStroke: [CGMutablePath]] {
        var paths: [RouteTileStroke: [CGMutablePath]] = [:]
        var filled: [RouteTileStroke: Int] = [:]
        let count = tile.segmentCount
        guard count > 0, budget > 0 else { return paths }
        let split = byBand && tile.hasDetail
        let span = tileSpan(zoom: tile.key.z)
        let perPixel = span / tilePixels
        let tileX = Double(tile.key.x) * span
        let tileY = Double(tile.key.y) * span
        let minPx = ((mapRect.minX - tileX) / perPixel).rounded(.down)
        let maxPx = ((mapRect.maxX - tileX) / perPixel).rounded(.up)
        let minPy = ((mapRect.minY - tileY) / perPixel).rounded(.down)
        let maxPy = ((mapRect.maxY - tileY) / perPixel).rounded(.up)
        let offsetX = tileX - origin.x
        let offsetY = tileY - origin.y
        for index in 0..<count {
            let s = tile.segment(index)
            let x1 = Double(s.x1), y1 = Double(s.y1), x2 = Double(s.x2), y2 = Double(s.y2)
            if max(x1, x2) < minPx || min(x1, x2) > maxPx || max(y1, y2) < minPy || min(y1, y2) > maxPy { continue }
            let visits = min(tile.weight(index), RouteTileStroke.maxVisits)
            let stroke = split
                ? RouteTileStroke(band: band(ofBin: tile.speedBin(index)), visits: visits)
                : RouteTileStroke(band: nil, visits: 1)
            let used = filled[stroke, default: 0]
            if used % maxSegmentsPerPath == 0 { paths[stroke, default: []].append(CGMutablePath()) }
            filled[stroke] = used + 1
            guard let path = paths[stroke]?.last else { continue }
            path.move(to: CGPoint(x: offsetX + x1 * perPixel, y: offsetY + y1 * perPixel))
            path.addLine(to: CGPoint(x: offsetX + x2 * perPixel, y: offsetY + y2 * perPixel))
            budget -= 1
            if budget <= 0 { break }
        }
        return paths
    }

    /// The speed ramp stop of a payload v2 speed bin: the stop nearest the bin's speed on the ramp
    /// (`TTRoute.speedPosition`, as build 13's bands were), nil without a speed.
    static func band(ofBin bin: Int?) -> Int? {
        guard let bin, let speed = RouteTilePayload.speed(ofBin: bin) else { return nil }
        let last = TTRoute.speedStops.count - 1
        return min(last, max(0, Int((TTRoute.speedPosition(speed) * Double(last)).rounded())))
    }

    /// The colour of a speed band: its stop on the speed ramp, or the glow colour without one.
    static func colour(band: Int?) -> CGColor {
        guard let band, TTRoute.speedStops.indices.contains(band) else { return TTRoute.glow }
        return TTRoute.speedStops[band]
    }
}

/// One stroke of a route tile draw: a speed band (nil: the glow colour) and the visits that set its alpha
/// (`TTRoute.coreAlpha`, which stops rising at `maxVisits`).
struct RouteTileStroke: Hashable {
    /// `TTRoute.coreAlpha` is 1 from three visits at the all-time base alpha; heavier segments share it.
    static let maxVisits = 3
    var band: Int?
    var visits: Int
}

/// One overlay over the whole world for the hub route tiles, under the glow overlay.
public final class RouteTileOverlay: NSObject, MKOverlay {
    public var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: 0, longitude: 0) }
    public var boundingMapRect: MKMapRect { .world }
}

/// Draws the cached route tiles under each MapKit draw tile in speed colour and with visit brightness from
/// the segment weights (payload v2; a v1 tile in the glow colour at one visit), clipped by the same zone
/// circles as the glow lines (`GlowRenderCore.clipOut`;
/// tiles are held back while a day or area deletion is unconfirmed, `MapModel.drawsFromTiles`), and asks
/// the tile source for what is missing or not yet revalidated; a tile that arrives redraws its area.
public final class RouteTileOverlayRenderer: MKOverlayRenderer, @unchecked Sendable {
    private struct Content {
        var enabled = false
        var clipCircles: [ZoneCircle] = []
        var revision = -1
    }

    private let content = Mutex(Content())
    private let tiles: any RouteTileProviding
    /// Keys with a partial-tile retry scheduled, so each is scheduled once.
    private let retrying = Mutex(Set<RouteTileKey>())

    public init(overlay: RouteTileOverlay, tiles: any RouteTileProviding) {
        self.tiles = tiles
        super.init(overlay: overlay)
    }

    public var revision: Int { content.withLock { $0.revision } }

    /// Turns tile drawing on or off and replaces the clip circles; redraws everything.
    public func show(enabled: Bool, clipCircles: [ZoneCircle], revision: Int) {
        content.withLock { $0 = Content(enabled: enabled, clipCircles: clipCircles, revision: revision) }
        setNeedsDisplay()
    }

    override public func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        let content = self.content.withLock { $0 }
        guard content.enabled else { return }
        let lineWidth = GlowOverlayContent.lineWidthPoints / zoomScale
        let reach = Double(lineWidth * TTRoute.haloWidthFactor)
        let zoom = RouteTileGeometry.dataZoom(for: zoomScale)
        let wanted = RouteTileGeometry.keys(in: mapRect.insetBy(dx: -reach, dy: -reach), zoom: zoom)
        let tiles = self.tiles
        let drawable = RouteTileGeometry.drawable(wanted, from: tiles.cachedTile)
        request(RouteTileGeometry.toLoad(wanted, from: tiles.cachedTile))
        guard !drawable.isEmpty else { return }

        let origin = overlay.boundingMapRect.origin
        context.saveGState()
        defer { context.restoreGState() }
        GlowRenderCore.clipOut(content.clipCircles, projection: MapPointProjection(origin: origin), in: context)
        context.setBlendMode(.plusLighter)
        // Butt caps and bevel joins (9C, after Tesatlas): round caps on thousands of two-point subpaths
        // made Quartz fill a cap per endpoint, about 300 ms a dense tile on a device.
        context.setLineCap(.butt)
        context.setLineJoin(.bevel)
        var budget = RouteTileGeometry.maxSegmentsPerDraw
        for tile in drawable where budget > 0 {
            let paths = RouteTileGeometry.paths(
                of: tile, within: mapRect.insetBy(dx: -reach, dy: -reach), origin: origin, byBand: true, budget: &budget)
            for (stroke, batches) in paths {
                let colour = RouteTileGeometry.colour(band: stroke.band)
                let alpha = TTRoute.coreAlpha(base: GlowOverlayContent.baseAlpha, visits: stroke.visits)
                for path in batches {
                    self.stroke(path, colour, width: lineWidth * TTRoute.haloWidthFactor, alpha: alpha * TTRoute.haloAlpha, in: context)
                    self.stroke(path, colour, width: lineWidth, alpha: alpha, in: context)
                }
            }
        }
    }

    private func stroke(_ path: CGPath, _ colour: CGColor, width: CGFloat, alpha: CGFloat, in context: CGContext) {
        context.setLineWidth(width)
        context.setStrokeColor(colour.copy(alpha: alpha) ?? colour)
        context.addPath(path)
        context.strokePath()
    }

    /// Loads `keys` off the drawing thread; the area of each tile that changed is drawn again as soon as
    /// that tile is in. A partial tile (the hub still warming) has its area drawn again when its retry is
    /// due, which asks for it again; the store's growing wait sets when, and never sooner than
    /// `minimumRetryDelay`.
    private func request(_ keys: [RouteTileKey]) {
        guard !keys.isEmpty else { return }
        let tiles = self.tiles
        Task.detached(priority: .utility) { [weak self] in
            await tiles.load(keys) { [weak self] changed in
                guard let renderer = self else { return }
                let area = changed.map(RouteTileGeometry.mapRect).reduce(MKMapRect.null) { $0.union($1) }
                Task { @MainActor in renderer.setNeedsDisplay(area) }
            }
            self?.scheduleRetry(keys)
        }
    }

    /// The shortest wait before a partial tile's area is drawn again, whatever its retry date says.
    static let minimumRetryDelay: TimeInterval = 1

    private func scheduleRetry(_ keys: [RouteTileKey]) {
        let fresh = retrying.withLock { scheduled in keys.filter { !scheduled.contains($0) } }
        guard let due = tiles.retryDate(for: fresh) else { return }
        let partial = fresh.filter { tiles.retryDate(for: [$0]) != nil }
        retrying.withLock { $0.formUnion(partial) }
        let delay = max(Self.minimumRetryDelay, due.timeIntervalSinceNow + 0.05)
        Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self else { return }
            self.retrying.withLock { $0.subtract(partial) }
            let area = partial.map(RouteTileGeometry.mapRect).reduce(MKMapRect.null) { $0.union($1) }
            await MainActor.run { self.setNeedsDisplay(area) }
        }
    }
}
#endif
