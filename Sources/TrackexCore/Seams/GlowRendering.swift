import CoreGraphics

/// Maps coordinates to the drawing surface.
public protocol GlowProjection: Sendable {
    func point(for coordinate: Coordinate) -> CGPoint
    /// Drawing units per metre at a coordinate, for clip circles.
    func unitsPerMetre(at coordinate: Coordinate) -> CGFloat
    /// Drawing units per metre to scale `circle`'s radius by so the drawn circle holds every point of the zone:
    /// the largest scale across it. Defaults to the centre's (a projection whose scale does not vary).
    func unitsPerMetre(across circle: ZoneCircle) -> CGFloat
    /// The drawing width of one turn of the world when the surface repeats it east and west (a world map); nil
    /// for a surface that does not wrap. A clip circle is cut at each of its copies (round 2 review).
    var wrapWidth: CGFloat? { get }
}

extension GlowProjection {
    public func unitsPerMetre(across circle: ZoneCircle) -> CGFloat { unitsPerMetre(at: circle.centre) }
    public var wrapWidth: CGFloat? { nil }
}

public struct GlowStyle: Sendable, Hashable {
    public var lineWidth: CGFloat
    /// Alpha of one visit; brightness grows additively with `visits` and overlaps.
    public var baseAlpha: CGFloat

    /// Lines are always coloured by speed on the fixed scale; an unknown speed uses the amber glow colour.
    public init(lineWidth: CGFloat, baseAlpha: CGFloat) {
        self.lineWidth = lineWidth
        self.baseAlpha = baseAlpha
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
