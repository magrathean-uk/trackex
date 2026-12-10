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
        let perPath = max(1, maxSegmentsPerPath)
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
            let stroke = split
                ? RouteTileStroke(band: band(ofBin: tile.speedBin(index)), bucket: TrackexRoute.visitBucket(tile.weight(index)))
                : RouteTileStroke(band: nil, bucket: 0)
            let used = filled[stroke, default: 0]
            if used % perPath == 0 { paths[stroke, default: []].append(CGMutablePath()) }
            filled[stroke] = used + 1
            guard let path = paths[stroke]?.last else { continue }
            path.move(to: CGPoint(x: offsetX + x1 * perPixel, y: offsetY + y1 * perPixel))
            path.addLine(to: CGPoint(x: offsetX + x2 * perPixel, y: offsetY + y2 * perPixel))
            budget -= 1
            if budget <= 0 { break }
        }
        return paths
    }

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
        var generation = -1
    }

    private let content = Mutex(Content())
    private let tiles: any RouteTileProviding
    /// Keys with a partial-tile retry scheduled, so each is scheduled once.
    private let retrying = Mutex(Set<RouteTileKey>())
    /// The sleeping partial-tile retries, cancelled with the loads when the map goes away (APP-10); nil once
    /// stopped, when no retry is scheduled any more.
    private let retries = Mutex<[UUID: Task<Void, Never>]?>([:])
    /// Debounced, cancellable loading (M3).
    let scheduler: RouteTileLoadScheduler
    /// Called on the main actor after tiles arrived, empty ones included, so the map judges again whether any
    /// route is in view ("Show My Routes", APP-12).
    public var onTilesArrived: (@MainActor @Sendable () -> Void)? {
        get { tilesArrived.withLock { $0 } }
        set { tilesArrived.withLock { $0 = newValue } }
    }
    private let tilesArrived = Mutex<(@MainActor @Sendable () -> Void)?>(nil)

    public init(overlay: RouteTileOverlay, tiles: any RouteTileProviding) {
        self.tiles = tiles
        scheduler = RouteTileLoadScheduler(cached: { [tiles] in tiles.cachedTile($0) })
        super.init(overlay: overlay)
    }

    deinit { stopLoading() }

    /// Cancels every tile load and partial-tile retry this renderer started (the map went away).
    public func stopLoading() {
        scheduler.stop()
        let sleeping = retries.withLock { retries in
            defer { retries = nil }
            return retries.map { Array($0.values) } ?? []
        }
        sleeping.forEach { $0.cancel() }
    }

    public var revision: Int { content.withLock { $0.revision } }

    /// Bench and test seam: receives each invalidation (nil: the whole overlay) instead of MapKit.
    let invalidationHook = Mutex<(@Sendable (MKMapRect?) -> Void)?>(nil)

    /// The zoom scale of the latest draw, to widen an invalidated area by a line's reach; 0 before any.
    let lastZoomScale = Mutex<Double>(0)

    /// Marks `rect` (nil: everything) for drawing again, widened by the reach of a line's halo at the zoom
    /// last drawn, so ink spilling over a tile edge is repainted with it.
    func invalidate(_ rect: MKMapRect?) {
        let scale = lastZoomScale.withLock { $0 }
        let area = rect.map { rect in
            guard scale > 0 else { return rect }
            let reach = Double(TrackexRoute.allTimeMaximumReach) / scale
            return rect.insetBy(dx: -reach, dy: -reach)
        }
        MapPerf.noteInvalidation(full: area == nil)
        if let hook = invalidationHook.withLock({ $0 }) { return hook(area) }
        if let area { setNeedsDisplay(area) } else { setNeedsDisplay() }
    }

    /// Turns tile drawing on or off and replaces the clip circles. Everything is drawn again when tiles turn on
    /// or off, the clip circles change or `generation` moved (`MapModel.drawGeneration`: deletions, zones, the
    /// tile answer, a recovery boundary); a revision alone (pending points, today's read) repaints nothing here,
    /// and an arrived tile repaints its own area.
    public func show(enabled: Bool, clipCircles: [ZoneCircle], revision: Int, generation: Int? = nil) {
        let next = Content(enabled: enabled, clipCircles: clipCircles, revision: revision, generation: generation ?? revision)
        let repaint = content.withLock { current in
            defer { current = next }
            return current.enabled != next.enabled || current.clipCircles != next.clipCircles
                || current.generation != next.generation
        }
        if repaint { invalidate(nil) }
    }

    override public func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        MapPerf.measure(.tileDraw) { drawTiles(mapRect, zoomScale: zoomScale, in: context) }
    }

    private func drawTiles(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        let content = self.content.withLock { $0 }
        guard content.enabled else { return }
        lastZoomScale.withLock { $0 = Double(zoomScale) }
        // M7: the width tier of this zoom, constant on screen within it; no halo pass at overview (M5).
        let tier = TrackexRoute.allTimeStroke(zoomScale: zoomScale)
        let lineWidth = tier.coreWidth / zoomScale
        let haloWidth = tier.haloWidth / zoomScale
        let reach = Double(max(lineWidth, haloWidth))
        let zoom = RouteTileGeometry.dataZoom(for: zoomScale)
        let padded = mapRect.insetBy(dx: -reach, dy: -reach)
        let wanted = RouteTileGeometry.keys(in: padded, zoom: zoom)
        let tiles = self.tiles
        let plan = RouteTileHitTest.plan(wanted, from: tiles.cachedTile)
        request(RouteTileGeometry.toLoad(wanted, from: tiles.cachedTile), drawn: wanted)
        guard !plan.isEmpty else { return }

        let origin = overlay.boundingMapRect.origin
        context.saveGState()
        defer { context.restoreGState() }
        GlowRenderCore.clipOut(content.clipCircles, projection: MapPointProjection(origin: origin), in: context)
        // Butt caps and bevel joins (9C, after Tesatlas): round caps on thousands of two-point subpaths
        // made Quartz fill a cap per endpoint, about 300 ms a dense tile on a device.
        context.setLineCap(.butt)
        context.setLineJoin(.bevel)
        let parts = strokeParts(plan, within: padded, reach: reach, origin: origin)
        strokeParts(parts, lineWidth: lineWidth, haloWidth: haloWidth, in: context)
    }

    /// One drawn tile's strokes, with the clip of a stand-in ancestor (nil: none).
    private typealias Part = (clip: [CGRect]?, paths: [RouteTileStroke: [CGMutablePath]])

    /// Every drawn tile's strokes first, each with the clip of a stand-in ancestor, so the halos of all of them
    /// go into one capped layer and the cores of all of them are drawn in one band order (B4, M8).
    private func strokeParts(_ plan: [RouteTileDrawItem], within padded: MKMapRect, reach: Double, origin: MKMapPoint) -> [Part] {
        var budget = RouteTileGeometry.maxSegmentsPerDraw
        var parts: [Part] = []
        for item in plan where budget > 0 {
            guard let clips = item.clips else {
                parts.append((nil, RouteTileGeometry.paths(of: item.tile, within: padded, origin: origin, byBand: true, budget: &budget)))
                continue
            }
            // A stand-in ancestor: only inside the areas of the tiles it stands in for.
            let areas = clips.map(RouteTileGeometry.mapRect).filter { $0.intersects(padded) }
            guard !areas.isEmpty else { continue }
            let within = areas.reduce(MKMapRect.null) { $0.union($1) }.insetBy(dx: -reach, dy: -reach).intersection(padded)
            parts.append((
                areas.map { CGRect(x: $0.minX - origin.x, y: $0.minY - origin.y, width: $0.width, height: $0.height) },
                RouteTileGeometry.paths(of: item.tile, within: within, origin: origin, byBand: true, budget: &budget)))
        }
        return parts
    }

    /// The halos of `parts` in one capped layer (none at overview, `haloWidth` 0), then their cores band by band
    /// with normal blending, so a faster band of one tile is never under a slower one of the next.
    private func strokeParts(_ parts: [Part], lineWidth: CGFloat, haloWidth: CGFloat, in context: CGContext) {
        func each(_ order: [RouteTileStroke], _ body: (RouteTileStroke, CGMutablePath) -> Void) {
            for part in parts {
                if let clip = part.clip {
                    context.saveGState()
                    context.clip(to: clip)
                }
                for stroke in order { for path in part.paths[stroke] ?? [] { body(stroke, path) } }
                if part.clip != nil { context.restoreGState() }
            }
        }
        let order = Set(parts.flatMap(\.paths.keys)).sorted(by: RouteTileStroke.drawsBefore)
        if haloWidth > 0 {
            GlowRenderCore.haloLayer(in: context) {
                each(order) { stroke, path in
                    self.stroke(path, RouteTileGeometry.colour(band: stroke.band), width: haloWidth,
                                alpha: TrackexRoute.haloLayerAlpha(core: stroke.alpha), in: context)
                }
            }
        }
        context.setBlendMode(.normal)
        for stroke in order {
            each([stroke]) { _, path in
                self.stroke(path, RouteTileGeometry.colour(band: stroke.band), width: lineWidth, alpha: stroke.alpha, in: context)
            }
        }
    }

    private func stroke(_ path: CGPath, _ colour: CGColor, width: CGFloat, alpha: CGFloat, in context: CGContext) {
        context.setLineWidth(width)
        context.setStrokeColor(colour.copy(alpha: alpha) ?? colour)
        context.addPath(path)
        context.strokePath()
        MapPerf.noteStroke()
    }

    /// Hands `keys` to the scheduler (debounced, one batch for many draws, dropped on a zoom change); the area
    /// of each tile that changed is drawn again as soon as that tile is in. A partial tile (the hub still
    /// warming) has its area drawn again when its retry is due, which asks for it again; the store's growing
    /// wait sets when, and never sooner than `minimumRetryDelay`.
    private func request(_ keys: [RouteTileKey], drawn: [RouteTileKey]) {
        guard !keys.isEmpty || !drawn.isEmpty else { return }
        scheduler.request(keys, drawn: drawn) { [weak self] keys in await self?.load(keys) }
    }

    /// The camera settled at `zoomScale` (the map view's region change): loads for other zooms are dropped.
    public func cameraMoved(zoomScale: MKZoomScale) {
        scheduler.cameraMoved(toZoom: RouteTileGeometry.dataZoom(for: zoomScale))
    }

    private func load(_ keys: [RouteTileKey]) async {
        let tiles = self.tiles
        await MapPerf.measure(.tileLoad) {
            await tiles.load(keys) { [weak self] changed in
                guard let renderer = self else { return }
                if !changed.isEmpty, let arrived = renderer.onTilesArrived { Task { @MainActor in arrived() } }
                let shown = renderer.lastZoomScale.withLock { $0 }
                let zoom = shown > 0 ? RouteTileGeometry.dataZoom(for: MKZoomScale(shown)) : nil
                let relevant = changed.filter { RouteTileGeometry.changesDrawing($0, atZoom: zoom, cache: tiles.cachedTile) }
                guard !relevant.isEmpty else { return }
                let area = relevant.map(RouteTileGeometry.mapRect).reduce(MKMapRect.null) { $0.union($1) }
                Task { @MainActor in renderer.invalidate(area) }
            }
        }
        guard !Task.isCancelled else { return }
        scheduleRetry(keys)
    }

    /// The shortest wait before a partial tile's area is drawn again, whatever its retry date says.
    static let minimumRetryDelay: TimeInterval = 1

    private func scheduleRetry(_ keys: [RouteTileKey]) {
        let fresh = retrying.withLock { scheduled in keys.filter { !scheduled.contains($0) } }
        guard let due = tiles.retryDate(for: fresh) else { return }
        let partial = fresh.filter { tiles.retryDate(for: [$0]) != nil }
        retrying.withLock { $0.formUnion(partial) }
        let delay = max(Self.minimumRetryDelay, due.timeIntervalSinceNow + 0.05)
        let id = UUID()
        retries.withLock { retries in
            guard retries != nil else { return }
            retries?[id] = Task.detached(priority: .utility) { [weak self] in
                let slept: Void? = try? await Task.sleep(for: .seconds(delay))
                guard let self else { return }
                let live = self.retries.withLock { $0?.removeValue(forKey: id) != nil }
                self.retrying.withLock { $0.subtract(partial) }
                guard slept != nil, live else { return }
                let area = partial.map(RouteTileGeometry.mapRect).reduce(MKMapRect.null) { $0.union($1) }
                await MainActor.run { self.invalidate(area) }
            }
        }
    }
}
#endif
