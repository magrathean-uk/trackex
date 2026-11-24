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
    /// saturated), and for a missing one its nearest cached ancestor, each tile once.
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
            for level in 1...placeholderLevels {
                if let ancestor = key.ancestor(levels: level), let tile = cache(ancestor) {
                    add(tile)
                    break
                }
            }
        }
        return result
    }

    /// The keys to load for `wanted`: each wanted tile, plus the z12 ancestor of a saturated one.
    static func toLoad(_ wanted: [RouteTileKey], from cache: (RouteTileKey) -> RouteTile?) -> [RouteTileKey] {
        wanted + wanted.compactMap { key in
            guard key.z > saturatedFallbackZoom, cache(key)?.isSaturated == true else { return nil }
            return key.ancestor(levels: key.z - saturatedFallbackZoom)
        }
    }

    /// The segments of `tile` that reach `mapRect` (padded by `padding` map points), as one path in map
    /// points relative to `origin`. Culling happens in tile pixels, so a z12 tile drawn at z16 walks
    /// its segments once per draw tile without building points it does not need.
    static func path(of tile: RouteTile, within mapRect: MKMapRect, padding: Double, origin: MKMapPoint) -> CGMutablePath {
        paths(of: tile, within: mapRect, padding: padding, origin: origin, byBand: false)[nil] ?? CGMutablePath()
    }

    /// As `path`, split by speed band when `byBand` (key nil: no band, drawn in the glow colour).
    static func paths(
        of tile: RouteTile, within mapRect: MKMapRect, padding: Double, origin: MKMapPoint, byBand: Bool
    ) -> [Int?: CGMutablePath] {
        var paths: [Int?: CGMutablePath] = [:]
        let count = tile.segmentCount
        guard count > 0 else { return paths }
        let split = byBand && tile.hasDetail
        let span = tileSpan(zoom: tile.key.z)
        let perPixel = span / tilePixels
        let tileX = Double(tile.key.x) * span
        let tileY = Double(tile.key.y) * span
        let minPx = ((mapRect.minX - padding - tileX) / perPixel).rounded(.down)
        let maxPx = ((mapRect.maxX + padding - tileX) / perPixel).rounded(.up)
        let minPy = ((mapRect.minY - padding - tileY) / perPixel).rounded(.down)
        let maxPy = ((mapRect.maxY + padding - tileY) / perPixel).rounded(.up)
        let offsetX = tileX - origin.x
        let offsetY = tileY - origin.y
        for index in 0..<count {
            let s = tile.segment(index)
            let x1 = Double(s.x1), y1 = Double(s.y1), x2 = Double(s.x2), y2 = Double(s.y2)
            if max(x1, x2) < minPx || min(x1, x2) > maxPx || max(y1, y2) < minPy || min(y1, y2) > maxPy { continue }
            let band = split ? tile.band(index) : nil
            let path = paths[band] ?? CGMutablePath()
            paths[band] = path
            path.move(to: CGPoint(x: offsetX + x1 * perPixel, y: offsetY + y1 * perPixel))
            path.addLine(to: CGPoint(x: offsetX + x2 * perPixel, y: offsetY + y2 * perPixel))
        }
        return paths
    }

    /// The colour of a speed band: its stop on the speed ramp, or the glow colour without one.
    static func colour(band: Int?) -> CGColor {
        guard let band, TTRoute.speedStops.indices.contains(band) else { return TTRoute.glow }
        return TTRoute.speedStops[band]
    }
}

/// One overlay over the whole world for the hub route tiles, under the glow overlay.
public final class RouteTileOverlay: NSObject, MKOverlay {
    public var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: 0, longitude: 0) }
    public var boundingMapRect: MKMapRect { .world }
}

/// Draws the cached route tiles under each MapKit draw tile in speed colour (build 13; a v1 tile without
/// bands in the glow colour), clipped by the same zone circles as the glow lines (`GlowRenderCore.clipOut`;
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
        context.setLineCap(.round)
        context.setLineJoin(.round)
        let alpha = TTRoute.coreAlpha(base: GlowOverlayContent.baseAlpha, visits: 1)
        for tile in drawable {
            let paths = RouteTileGeometry.paths(
                of: tile, within: mapRect, padding: reach, origin: origin, byBand: true)
            for (band, path) in paths where !path.isEmpty {
                let colour = RouteTileGeometry.colour(band: band)
                stroke(path, colour, width: lineWidth * TTRoute.haloWidthFactor, alpha: alpha * TTRoute.haloAlpha, in: context)
                stroke(path, colour, width: lineWidth, alpha: alpha, in: context)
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
