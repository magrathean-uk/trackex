#if os(iOS) || os(macOS)
import MapKit
import Synchronization
import TrackexCore

/// One overlay over the whole world; `GlowOverlayRenderer` draws every route into it.
public final class GlowOverlay: NSObject, MKOverlay {
    public var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: 0, longitude: 0) }
    public var boundingMapRect: MKMapRect { .world }
}

/// What the glow overlay draws: the visible lines with their map-point bounds, the clip circles and
/// the colour mode. Built on the main actor whenever the map's selection changes; read by MapKit's
/// tile drawing on any thread.
public struct GlowOverlayContent: Sendable {
    /// Width of a line's core on screen at city zoom, in points (`TrackexRoute.allTimeStroke` has the tiers).
    public static let lineWidthPoints: CGFloat = TrackexRoute.allTimeLineWidth
    /// Alpha of one visit; brightness adds up with visits and overlapping routes.
    public static let baseAlpha: CGFloat = TrackexRoute.allTimeBaseAlpha

    struct Entry: Sendable {
        let date: LocalDay
        let line: TrackLine
        let bounds: MKMapRect
    }

    let entries: [Entry]
    /// Entry indices ordered by the left edge of their bounds, with those edges and the widest bounds,
    /// so a tile only looks at entries whose horizontal span can reach it.
    private let indexByMinX: [Int]
    private let sortedMinX: [Double]
    private let widest: Double
    public let clipCircles: [ZoneCircle]
    /// The box around what is drawn: the lines cut at the clip circles, so a stretch hidden by a zone or a deleted
    /// area does not pull the fit or the return control towards it (#296); null when nothing is drawn. Worked out
    /// once with the content, off the main actor in `prepared`: with a zone it looks at every edge.
    public let visibleBounds: MKMapRect
    /// Changes whenever the content does, so the map view swaps content only when needed.
    public let revision: Int

    public init(days: [DayTrack], clipCircles: [ZoneCircle], revision: Int) {
        // Never cancelled, so always built.
        let built = Self.entries(of: days, cancelled: { false }) ?? []
        self.init(
            entries: built, order: Self.order(of: built, cancelled: { false }) ?? Array(built.indices),
            visibleBounds: Self.visibleBounds(of: built, clipCircles: clipCircles, cancelled: { false }) ?? .null,
            clipCircles: clipCircles, revision: revision)
    }

    /// The content built off the main actor (APP-10): nil as soon as `cancelled` says so, checked once per day,
    /// every `cancellationStride` comparisons of the index sort and while the lines are cut at the clip circles.
    static func prepared(
        days: [DayTrack], clipCircles: [ZoneCircle], revision: Int, cancelled: () -> Bool
    ) -> GlowOverlayContent? {
        guard let built = entries(of: days, cancelled: cancelled), !cancelled(),
              let order = order(of: built, cancelled: cancelled),
              let visible = visibleBounds(of: built, clipCircles: clipCircles, cancelled: cancelled)
        else { return nil }
        return GlowOverlayContent(
            entries: built, order: order, visibleBounds: visible, clipCircles: clipCircles, revision: revision)
    }

    private static func visibleBounds(
        of built: [Entry], clipCircles: [ZoneCircle], cancelled: () -> Bool
    ) -> MKMapRect? {
        guard !clipCircles.isEmpty else {
            return built.reduce(MKMapRect.null) { $0.union(drawnBounds(of: $1.line.coordinates, box: $1.bounds)) }
        }
        return DayRouteFraming.visibleBounds(of: built.map(\.line), clipCircles: clipCircles, cancelled: cancelled)
    }

    private struct Cancelled: Error {}

    /// Entry indices ordered by the left edge of their bounds, ties by index; nil once `cancelled` says so, checked
    /// every `cancellationStride` comparisons (APP-10).
    private static func order(of built: [Entry], cancelled: () -> Bool) -> [Int]? {
        var comparisons = 0
        return try? built.indices.sorted { a, b in
            if comparisons % cancellationStride == 0, cancelled() { throw Cancelled() }
            comparisons += 1
            return built[a].bounds.minX != built[b].bounds.minX ? built[a].bounds.minX < built[b].bounds.minX : a < b
        }
    }

    private static func entries(of days: [DayTrack], cancelled: () -> Bool) -> [Entry]? {
        var built: [Entry] = []
        for track in days {
            if cancelled() { return nil }
            for line in track.lines where line.coordinates.count >= 2 {
                built.append(Entry(date: track.date, line: line, bounds: bounds(of: line.coordinates)))
            }
        }
        return built
    }

    private init(
        entries built: [Entry], order: [Int], visibleBounds: MKMapRect, clipCircles: [ZoneCircle], revision: Int
    ) {
        entries = built
        indexByMinX = order
        sortedMinX = order.map { built[$0].bounds.minX }
        widest = built.map(\.bounds.width).max() ?? 0
        self.clipCircles = clipCircles
        self.revision = revision
        self.visibleBounds = visibleBounds
    }

    public static let empty = GlowOverlayContent(days: [], clipCircles: [], revision: 0)

    /// The most changed lines repainted area by area; past it the whole overlay is repainted.
    static let maxChangedAreas = 64
    /// Lines compared between two checks for cancellation.
    static let cancellationStride = 64

    /// The bounds of the lines in `self` and not in `previous` and those gone since, matched by day and a digest
    /// of every vertex, the source and the cut circles (a growing pending line changes its count; a corrected
    /// interior vertex or a different cut changes the digest, #300); nil when the clip circles differ or more
    /// than `maxChangedAreas` lines changed. A caller uses it only while nothing that reshapes old lines (a
    /// deletion, a deleted area, a level) changed (`MapModel.drawGeneration`).
    /// Off the main actor, `cancelled` is checked every `cancellationStride` lines and ends it with nil (APP-10).
    func changedAreas(from previous: GlowOverlayContent, cancelled: () -> Bool = { false }) -> [MKMapRect]? {
        guard clipCircles == previous.clipCircles else { return nil }
        var counts: [Fingerprint: Int] = [:]
        for (index, entry) in previous.entries.enumerated() {
            if index % Self.cancellationStride == 0, cancelled() { return nil }
            counts[Fingerprint(entry), default: 0] += 1
        }
        var unmatched = previous.entries.count
        var areas: [MKMapRect] = []
        for (index, entry) in entries.enumerated() {
            if index % Self.cancellationStride == 0, cancelled() { return nil }
            let key = Fingerprint(entry)
            if let count = counts[key], count > 0 {
                counts[key] = count - 1
                unmatched -= 1
            } else {
                areas.append(entry.bounds)
                if areas.count > Self.maxChangedAreas { return nil }
            }
        }
        // Every previous line was found again, so none is gone: no digest of them all once more.
        guard unmatched > 0 else { return cancelled() ? nil : areas }
        return Self.adding(gone: previous, counts: counts, to: areas, cancelled: cancelled)
    }

    /// `areas` with the bounds of the lines of `previous` left in `counts` (gone since), checking `cancelled` every
    /// `cancellationStride` lines (APP-10); nil once cancelled or past `maxChangedAreas`.
    private static func adding(
        gone previous: GlowOverlayContent, counts: [Fingerprint: Int], to areas: [MKMapRect], cancelled: () -> Bool
    ) -> [MKMapRect]? {
        var counts = counts, areas = areas
        for (index, entry) in previous.entries.enumerated() {
            if index % cancellationStride == 0, cancelled() { return nil }
            let key = Fingerprint(entry)
            guard let count = counts[key], count > 0 else { continue }
            counts[key] = count - 1
            areas.append(entry.bounds)
            if areas.count > maxChangedAreas { return nil }
        }
        return areas
    }

    private struct Fingerprint: Hashable {
        var date: LocalDay
        var count: Int
        var first: Coordinate
        var last: Coordinate
        var speed: Double?
        var visits: Int
        /// A 64-bit digest of every drawing input (each vertex, the source and the cut circles), so a moved
        /// interior vertex or a different cut is a different line although its ends, count and speed match (#300).
        var shape: UInt64

        init(_ entry: Entry) {
            date = entry.date
            count = entry.line.coordinates.count
            first = entry.line.coordinates[0]
            last = entry.line.coordinates[entry.line.coordinates.count - 1]
            speed = entry.line.meanSpeed
            visits = entry.line.visits
            shape = Self.digest(entry.line)
        }

        /// FNV-1a over the bit patterns: one pass, run off the main actor with the comparison.
        private static func digest(_ line: TrackLine) -> UInt64 {
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            func mix(_ value: UInt64) {
                hash = (hash ^ value) &* 0x0000_0100_0000_01b3
            }
            for coordinate in line.coordinates {
                mix(coordinate.latitude.bitPattern)
                mix(coordinate.longitude.bitPattern)
            }
            for byte in line.source.rawValue.utf8 { mix(UInt64(byte)) }
            mix(UInt64(line.cutAt.count))
            for circle in line.cutAt {
                mix(circle.centre.latitude.bitPattern)
                mix(circle.centre.longitude.bitPattern)
                mix(circle.radiusMetres.bitPattern)
            }
            return hash
        }
    }

    /// The union of every line's bounds, or `MKMapRect.null` without lines.
    public var bounds: MKMapRect {
        entries.reduce(MKMapRect.null) { $0.union($1.bounds) }
    }

    /// The union of the bounds of what is drawn of every line of `days`, without building the draw index: what the one-off fit
    /// needs when the lines themselves are drawn from tiles. Null as soon as `cancelled` says so.
    public static func bounds(
        of days: [DayTrack], clipCircles: [ZoneCircle] = [], cancelled: () -> Bool = { false }
    ) -> MKMapRect {
        if !clipCircles.isEmpty {
            return DayRouteFraming.visibleBounds(
                of: days.flatMap(\.lines), clipCircles: clipCircles, cancelled: cancelled) ?? .null
        }
        var rect = MKMapRect.null
        for line in days.lazy.flatMap(\.lines) where line.coordinates.count >= 2 {
            if cancelled() { return .null }
            rect = rect.union(drawnBounds(of: line.coordinates, box: bounds(of: line.coordinates)))
        }
        return rect
    }

    /// The box around what is drawn of a line whose vertices lie in `box`: without the edges across the antimeridian,
    /// which the renderer leaves out (`GlowRenderCore.seamPieces`). Such an edge spans more than half the world, so a
    /// narrower box has none and is the answer.
    private static func drawnBounds(of coordinates: [Coordinate], box: MKMapRect) -> MKMapRect {
        guard box.width > MKMapRect.world.width / 2 else { return box }
        return GlowRenderCore.seamPieces(coordinates).reduce(MKMapRect.null) {
            $1.count >= 2 ? $0.union(bounds(of: $1)) : $0
        }
    }

    /// The lines whose bounds meet `rect`, each as a day of its own (lines are drawn one by one), in
    /// content order.
    func tracks(intersecting rect: MKMapRect) -> [DayTrack] {
        candidates(for: rect).sorted().compactMap { index in
            let entry = entries[index]
            return entry.bounds.intersects(rect) ? DayTrack(date: entry.date, lines: [entry.line]) : nil
        }
    }

    /// Indices of the entries whose horizontal span can reach `rect`; a superset of the hits.
    func candidates(for rect: MKMapRect) -> ArraySlice<Int> {
        let low = lowerBound(of: rect.minX - widest)
        let high = lowerBound(of: rect.maxX.nextUp)
        return low < high ? indexByMinX[low..<high] : []
    }

    /// First position whose left edge is at least `value`.
    private func lowerBound(of value: Double) -> Int {
        var low = 0, high = sortedMinX.count
        while low < high {
            let mid = (low + high) / 2
            if sortedMinX[mid] < value { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private static func bounds(of coordinates: [Coordinate]) -> MKMapRect {
        var minX = Double.infinity, minY = Double.infinity, maxX = -Double.infinity, maxY = -Double.infinity
        for coordinate in coordinates {
            let point = MKMapPoint(CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude))
            minX = min(minX, point.x)
            minY = min(minY, point.y)
            maxX = max(maxX, point.x)
            maxY = max(maxY, point.y)
        }
        return MKMapRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

/// Draws `GlowOverlayContent` through the `GlowRendering` seam (`GlowRenderCore` in the app), which
/// clips every zone and deleted area before drawing a line.
public final class GlowOverlayRenderer: MKOverlayRenderer, @unchecked Sendable {
    // MapKit calls `draw` on background threads; the content is swapped under this lock.
    private let content = Mutex(GlowOverlayContent.empty)
    private let renderer: any GlowRendering

    public init(overlay: GlowOverlay, renderer: any GlowRendering) {
        self.renderer = renderer
        super.init(overlay: overlay)
    }

    public var revision: Int { content.withLock { $0.revision } }

    /// Bench and test seam: receives each invalidation (nil: the whole overlay) instead of MapKit.
    let invalidationHook = Mutex<(@Sendable (MKMapRect?) -> Void)?>(nil)

    /// The zoom scale of the latest draw, to widen an invalidated area by a line's reach; 0 before any.
    private let lastZoomScale = Mutex<Double>(0)

    /// Marks `rect` (nil: everything) for drawing again, widened by the reach of a line's halo at the zoom
    /// last drawn.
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

    /// Replaces what is drawn and redraws every tile.
    public func show(_ next: GlowOverlayContent) {
        show(next, changedAreas: nil)
    }

    /// Replaces what is drawn and redraws only `changedAreas` (the bounds of the lines that came or went), or
    /// every tile when nil.
    public func show(_ next: GlowOverlayContent, changedAreas: [MKMapRect]?) {
        content.withLock { $0 = next }
        guard let changedAreas else { return invalidate(nil) }
        for area in MapInvalidation.coalesce(changedAreas) { invalidate(area) }
    }

    override public func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        MapPerf.measure(.localDraw) { drawLines(mapRect, zoomScale: zoomScale, in: context) }
    }

    private func drawLines(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        let content = self.content.withLock { $0 }
        lastZoomScale.withLock { $0 = Double(zoomScale) }
        // M7: the width tier of this zoom, constant on screen within it; no halo at overview.
        let tier = TrackexRoute.allTimeStroke(zoomScale: zoomScale)
        let lineWidth = tier.coreWidth / zoomScale
        let haloWidth = tier.haloWidth / zoomScale
        let margin = Double(max(lineWidth, haloWidth))
        let tracks = content.tracks(intersecting: mapRect.insetBy(dx: -margin, dy: -margin))
        guard !tracks.isEmpty else { return }
        let projection = MapPointProjection(origin: overlay.boundingMapRect.origin)
        let style = GlowStyle(lineWidth: lineWidth, baseAlpha: GlowOverlayContent.baseAlpha)
        if renderer is GlowRenderCore {
            GlowRenderCore(haloWidth: haloWidth)
                .draw(tracks, in: context, projection: projection, clipCircles: content.clipCircles, style: style)
        } else {
            renderer.draw(tracks, in: context, projection: projection, clipCircles: content.clipCircles, style: style)
        }
    }
}

/// The overlay renderer's drawing space: MapKit map points relative to the overlay's origin. The main map and
/// Day both draw through it, so a zone's clip is sized the same way on each (#171).
public struct MapPointProjection: GlowProjection {
    let origin: MKMapPoint

    public init(origin: MKMapPoint) { self.origin = origin }

    public func point(for coordinate: Coordinate) -> CGPoint {
        let point = MKMapPoint(CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude))
        return CGPoint(x: point.x - origin.x, y: point.y - origin.y)
    }

    /// Mercator scale on the contract's sphere, the one the hub and the zone filter measure metres
    /// on, raised by `clipSafety` to cover the scale change across a 5 km circle, so a clip circle
    /// is never drawn smaller than the zone it stands for.
    public func unitsPerMetre(at coordinate: Coordinate) -> CGFloat {
        let cosine = max(cos(coordinate.latitude * .pi / 180), 1e-6)
        return CGFloat(MKMapSize.world.width / (2 * .pi * Contract.earthRadiusMetres * cosine) * Self.clipSafety)
    }

    /// The scale at the zone's poleward edge, the largest across it (Mercator's scale grows with latitude), raised
    /// by `clipSafety`: a point of the zone projects at most its distance times that scale from the centre, so
    /// the drawn circle holds the whole zone also near the latitude limit, where the centre's scale falls short.
    public func unitsPerMetre(across circle: ZoneCircle) -> CGFloat {
        let reach = abs(circle.radiusMetres) / Contract.earthRadiusMetres * 180 / .pi
        let edge = min(abs(circle.centre.latitude) + reach, 89.999)
        return unitsPerMetre(at: Coordinate(latitude: edge, longitude: circle.centre.longitude))
    }

    /// The world repeats east and west, so a zone over the antimeridian is cut on both of its edges.
    public var wrapWidth: CGFloat? { CGFloat(MKMapSize.world.width) }

    static let clipSafety = 1.0025
}
#endif
