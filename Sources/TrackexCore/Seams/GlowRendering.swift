import CoreGraphics

/// Maps coordinates to the drawing surface.
public protocol GlowProjection: Sendable {
    func point(for coordinate: Coordinate) -> CGPoint
    /// Drawing units per metre at a coordinate, for clip circles.
    func unitsPerMetre(at coordinate: Coordinate) -> CGFloat
}

public struct GlowStyle: Sendable, Hashable {
    public var lineWidth: CGFloat
    /// Alpha of one visit; brightness grows additively with `visits` and overlaps.
    public var baseAlpha: CGFloat
    /// Colour by speed on the fixed scale instead of the single glow colour.
    public var colourBySpeed: Bool

    public init(lineWidth: CGFloat, baseAlpha: CGFloat, colourBySpeed: Bool) {
        self.lineWidth = lineWidth
        self.baseAlpha = baseAlpha
        self.colourBySpeed = colourBySpeed
    }
}

/// CoreGraphics drawing of track lines (interface 9), host-testable on macOS. Draws each line on
/// its own (never joins two lines) with an additive blend, after clipping out every clip circle.
public protocol GlowRendering: Sendable {
    func draw(
        _ tracks: [DayTrack],
        in context: CGContext,
        projection: some GlowProjection,
        clipCircles: [ZoneCircle],
        style: GlowStyle
    )
}
