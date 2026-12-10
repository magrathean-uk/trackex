#if os(iOS) || os(macOS)
import MapKit
import Synchronization
import TrackexCore

/// What the day map draws: the day's lines, the clip circles and the trip marks (`DayModel.tripMarks`).
public struct DayOverlayContent: Sendable, Hashable {
    public var day: LocalDay?
    public var lines: [TrackLine]
    public var clipCircles: [ZoneCircle]
    public var marks: [DayTripMark]

    public init(day: LocalDay?, lines: [TrackLine], clipCircles: [ZoneCircle], marks: [DayTripMark] = []) {
        self.day = day
        self.lines = lines
        self.clipCircles = clipCircles
        self.marks = marks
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
        DayTripMarks.draw(
            content.marks, in: context,
            projection: MapPointProjection(origin: overlay.boundingMapRect.origin), clipCircles: content.clipCircles,
            radius: TrackexRoute.tripMarkRadius / zoomScale)
    }
}

/// A8: where each trip of a day starts and ends, one pair of marks per trip, told apart by shape (an open ring
/// at the start, a filled square at the end), never by colour. Principle 4: a mark is left out whenever it would
/// reach into a zone or deleted area, so no mark is cut by a clip circle (a cut mark would trace its edge) and a
/// trip that starts or ends inside one shows no mark there; the route simply ends.
public enum DayTripMarks {
    /// One trip's first and last point.
    public struct Trip: Sendable, Equatable {
        public var start: Coordinate
        public var end: Coordinate
    }

    /// The trips of a day's lines: consecutive lines that meet (the day route's speed stretches share their
    /// boundary point) are one trip; a line that starts elsewhere starts the next.
    public static func trips(_ lines: [TrackLine]) -> [Trip] {
        var trips: [Trip] = []
        var previousEnd: Coordinate?
        for line in lines {
            guard let first = line.coordinates.first, let last = line.coordinates.last, line.coordinates.count >= 2 else { continue }
            if let end = previousEnd, end == first, !trips.isEmpty {
                trips[trips.count - 1].end = last
            } else {
                trips.append(Trip(start: first, end: last))
            }
            previousEnd = last
        }
        return trips
    }

    /// Whether a mark of `radius` drawing units at `point` keeps clear of every clip circle, with a margin of
    /// one more radius, also where the world repeats east and west.
    static func clear(_ point: CGPoint, radius: CGFloat, of clipCircles: [ZoneCircle], projection: some GlowProjection) -> Bool {
        let shifts: [CGFloat] = projection.wrapWidth.map { [0, -$0, $0] } ?? [0]
        for circle in clipCircles {
            let centre = projection.point(for: circle.centre)
            let reach = CGFloat(circle.radiusMetres) * projection.unitsPerMetre(across: circle) + radius * 2
            guard reach.isFinite, centre.x.isFinite, centre.y.isFinite else { return false }
            for shift in shifts where hypot(point.x - centre.x - shift, point.y - centre.y) < reach { return false }
        }
        return true
    }

    /// Draws the marks of `trips` that keep clear of every clip circle (`clear`), inside the clip as well.
    public static func draw(
        _ trips: [Trip], in context: CGContext, projection: some GlowProjection, clipCircles: [ZoneCircle], radius: CGFloat
    ) {
        let marks = trips.flatMap { [DayTripMark(kind: .end, coordinate: $0.end), DayTripMark(kind: .start, coordinate: $0.start)] }
        draw(marks, in: context, projection: projection, clipCircles: clipCircles, radius: radius)
    }

    /// Draws each mark that keeps clear of every clip circle and of its own `keepClear` circles (`clear`), inside
    /// the clip as well.
    public static func draw(
        _ marks: [DayTripMark], in context: CGContext, projection: some GlowProjection, clipCircles: [ZoneCircle],
        radius: CGFloat
    ) {
        guard !marks.isEmpty, radius > 0 else { return }
        context.saveGState()
        defer { context.restoreGState() }
        GlowRenderCore.clipOut(clipCircles, projection: projection, in: context)
        context.setBlendMode(.normal)
        context.setLineWidth(radius * 0.45)
        for mark in marks {
            let at = projection.point(for: mark.coordinate)
            guard clear(at, radius: radius, of: clipCircles + mark.keepClear, projection: projection) else { continue }
            switch mark.kind {
            case .end:
                let square = CGRect(x: at.x - radius * 0.85, y: at.y - radius * 0.85, width: radius * 1.7, height: radius * 1.7)
                context.setFillColor(TrackexRoute.tripMark)
                context.setStrokeColor(TrackexRoute.tripMarkEdge)
                context.addRect(square)
                context.drawPath(using: .fillStroke)
            case .start:
                let disc = CGRect(x: at.x - radius, y: at.y - radius, width: radius * 2, height: radius * 2)
                // An open ring: dark centre, near-white rim, dark edge outside it.
                context.setFillColor(TrackexRoute.tripMarkEdge)
                context.fillEllipse(in: disc)
                context.setStrokeColor(TrackexRoute.tripMark)
                context.strokeEllipse(in: disc.insetBy(dx: radius * 0.35, dy: radius * 0.35))
            }
        }
    }
}
#endif
