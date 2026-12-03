#if os(iOS) || os(macOS)
import MapKit
import Synchronization
import TrackexCore

/// What the day map draws: the day's lines and the clip circles.
public struct DayOverlayContent: Sendable, Hashable {
    public var day: LocalDay?
    public var lines: [TrackLine]
    public var clipCircles: [ZoneCircle]

    public init(day: LocalDay?, lines: [TrackLine], clipCircles: [ZoneCircle]) {
        self.day = day
        self.lines = lines
        self.clipCircles = clipCircles
    }

    public static let empty = DayOverlayContent(day: nil, lines: [], clipCircles: [])
}

/// Draws the day's route into the world-sized `GlowOverlay` with the day style, through the main map's
/// `MapPointProjection`, so a zone's clip is sized as on the main map (#171).
public final class DayOverlayRenderer: MKOverlayRenderer, @unchecked Sendable {
    // MapKit calls `draw` on background threads; the content is swapped under this lock.
    private let content = Mutex(DayOverlayContent.empty)
    private let renderer: any GlowRendering

    public init(overlay: GlowOverlay, renderer: any GlowRendering) {
        self.renderer = renderer
        super.init(overlay: overlay)
    }

    /// Replaces what is drawn; true when it changed, after which every tile is redrawn.
    @discardableResult
    public func show(_ next: DayOverlayContent) -> Bool {
        let changed = content.withLock { current in
            guard current != next else { return false }
            current = next
            return true
        }
        if changed { setNeedsDisplay() }
        return changed
    }

    override public func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        let content = self.content.withLock { $0 }
        guard let day = content.day, !content.lines.isEmpty else { return }
        renderer.draw(
            [DayTrack(date: day, lines: content.lines)], in: context,
            projection: MapPointProjection(origin: overlay.boundingMapRect.origin),
            clipCircles: content.clipCircles,
            style: GlowStyle(
                lineWidth: TrackexRoute.dayLineWidth / zoomScale, baseAlpha: TrackexRoute.dayBaseAlpha))
    }
}
#endif
