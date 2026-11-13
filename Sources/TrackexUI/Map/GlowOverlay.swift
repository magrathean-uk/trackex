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
    /// Width of a line's core on screen, in points; the halo is three times as wide.
    public static let lineWidthPoints: CGFloat = TTRoute.allTimeLineWidth
    /// Alpha of one visit; brightness adds up with visits and overlapping routes.
    public static let baseAlpha: CGFloat = TTRoute.allTimeBaseAlpha

    struct Entry: Sendable {
        let date: LocalDay
        let line: TrackLine
        let bounds: MKMapRect
    }

    let entries: [Entry]
    public let clipCircles: [ZoneCircle]
    public let colourBySpeed: Bool
    /// Changes whenever the content does, so the map view swaps content only when needed.
    public let revision: Int

    public init(days: [DayTrack], clipCircles: [ZoneCircle], colourBySpeed: Bool, revision: Int) {
        entries = days.flatMap { track in
            track.lines.compactMap { line -> Entry? in
                guard line.coordinates.count >= 2 else { return nil }
                return Entry(date: track.date, line: line, bounds: Self.bounds(of: line.coordinates))
            }
        }
        self.clipCircles = clipCircles
        self.colourBySpeed = colourBySpeed
        self.revision = revision
    }

    public static let empty = GlowOverlayContent(days: [], clipCircles: [], colourBySpeed: false, revision: 0)

    /// The union of every line's bounds, or `MKMapRect.null` without lines.
    public var bounds: MKMapRect {
        entries.reduce(MKMapRect.null) { $0.union($1.bounds) }
    }

    /// The lines whose bounds meet `rect`, each as a day of its own (lines are drawn one by one).
    func tracks(intersecting rect: MKMapRect) -> [DayTrack] {
        entries.compactMap { entry in
            entry.bounds.intersects(rect) ? DayTrack(date: entry.date, lines: [entry.line]) : nil
        }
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

    /// Replaces what is drawn and redraws every tile.
    public func show(_ next: GlowOverlayContent) {
        content.withLock { $0 = next }
        setNeedsDisplay()
    }

    override public func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        let content = self.content.withLock { $0 }
        let lineWidth = GlowOverlayContent.lineWidthPoints / zoomScale
        let margin = Double(lineWidth * 3)
        let tracks = content.tracks(intersecting: mapRect.insetBy(dx: -margin, dy: -margin))
        guard !tracks.isEmpty else { return }
        renderer.draw(
            tracks, in: context,
            projection: MapPointProjection(origin: overlay.boundingMapRect.origin),
            clipCircles: content.clipCircles,
            style: GlowStyle(
                lineWidth: lineWidth, baseAlpha: GlowOverlayContent.baseAlpha, colourBySpeed: content.colourBySpeed))
    }
}

/// The overlay renderer's drawing space: MapKit map points relative to the overlay's origin.
struct MapPointProjection: GlowProjection {
    let origin: MKMapPoint

    func point(for coordinate: Coordinate) -> CGPoint {
        let point = MKMapPoint(CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude))
        return CGPoint(x: point.x - origin.x, y: point.y - origin.y)
    }

    /// Mercator scale on the contract's sphere, the one the hub and the zone filter measure metres
    /// on, raised by `clipSafety` to cover the scale change across a 5 km circle, so a clip circle
    /// is never drawn smaller than the zone it stands for.
    func unitsPerMetre(at coordinate: Coordinate) -> CGFloat {
        let cosine = max(cos(coordinate.latitude * .pi / 180), 1e-6)
        return CGFloat(MKMapSize.world.width / (2 * .pi * Contract.earthRadiusMetres * cosine) * Self.clipSafety)
    }

    static let clipSafety = 1.0025
}
#endif
