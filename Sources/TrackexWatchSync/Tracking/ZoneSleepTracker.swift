import TrackexCore

/// Decides when the watch enters and leaves a zone from its fixes. Entering needs a fix inside a circle
/// with a known accuracy of `enterAccuracyLimit` or better; leaving needs a fix outside every circle by
/// more than `exitMarginMetres` and its own accuracy, so a low-accuracy fix does not flap in and out.
public struct ZoneSleepTracker: Codable, Hashable, Sendable {
    public enum Transition: Hashable, Sendable {
        case enter(ZoneCircle)
        case exit(ZoneCircle)
    }

    static let enterAccuracyLimit: Double = 100
    static let exitMarginMetres: Double = 20

    /// The circle the watch entered, nil while outside.
    public private(set) var current: ZoneCircle?

    public init() {}

    public mutating func update(coordinate: Coordinate, accuracy: Double, zones: ZoneSet) -> Transition? {
        if let current {
            if !zones.circles.contains(current) { return leave(current) }
            guard accuracy >= 0, let gap = zones.distanceToEdge(coordinate), gap > Self.exitMarginMetres + accuracy else { return nil }
            return leave(current)
        }
        guard accuracy >= 0, accuracy <= Self.enterAccuracyLimit, let circle = Self.deepest(coordinate, zones) else { return nil }
        self.current = circle
        return .enter(circle)
    }

    /// The zones changed: leaving a circle that no longer exists.
    public mutating func zonesChanged(_ zones: ZoneSet) -> Transition? {
        guard let current, !zones.circles.contains(current) else { return nil }
        return leave(current)
    }

    /// The circle containing `coordinate` most deeply, if any.
    static func deepest(_ coordinate: Coordinate, _ zones: ZoneSet) -> ZoneCircle? {
        zones.circles
            .compactMap { circle -> (ZoneCircle, Double)? in
                guard let gap = ZoneSet(circles: [circle]).distanceToEdge(coordinate), gap < 0 else { return nil }
                return (circle, gap)
            }
            .min { $0.1 < $1.1 }?.0
    }

    private mutating func leave(_ circle: ZoneCircle) -> Transition {
        current = nil
        return .exit(circle)
    }
}
