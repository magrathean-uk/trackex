import Foundation

/// The one admission rule for a position against the excluded zones, shared by the phone, the Watch and imports.
/// Unknown accuracy is settled first, then the fix's accuracy circle is compared with every zone:
///
/// - A generated rim point (`synthetic`) is a computed position, not a measurement: only its position counts.
/// - GPX, Timeline and Overland carry a position with no measured accuracy when it is unknown (-1): the position
///   is taken as recorded.
/// - A phone, Watch or Health fix records its accuracy, so an unknown one says nothing about where the device
///   was: it is withheld whenever there is a zone.
/// - Otherwise it is withheld when any part of its accuracy circle lies inside a zone. A circle that only
///   touches a rim is clear, as a point on a rim is outside.
public enum ZoneClearance {
    /// Rounding allowance for a fix whose accuracy equals its distance to the rim.
    static let tangentMetres = 1e-6

    enum Verdict: Equatable {
        /// May be recorded.
        case clear
        /// The position lies inside a zone.
        case inside
        /// The position lies outside, but its accuracy reaches into a zone.
        case uncertain
    }

    static func verdict(_ point: Point, circles: [ZoneCircle]) -> Verdict {
        guard !circles.isEmpty else { return .clear }
        var gap = Double.infinity
        for circle in circles {
            gap = min(gap, ZoneGeometry.distance(from: circle.centre, to: point.coordinate) - circle.radiusMetres)
        }
        if gap < 0 { return .inside }
        if point.synthetic { return .clear }
        let accuracy = point.horizontalAccuracy
        guard accuracy >= 0 else { return recordsAccuracy(point.source) ? .uncertain : .clear }
        return gap < accuracy - tangentMetres ? .uncertain : .clear
    }

    private static func recordsAccuracy(_ source: PointSource) -> Bool {
        switch source {
        case .phone, .watch, .health: true
        case .gpx, .timeline, .overland: false
        }
    }
}

extension ZoneSet {
    /// Whether `point` may not be recorded or persisted: inside a zone, or possibly inside one (`ZoneClearance`).
    /// `contains` stays the test for evidence that the device is inside.
    public func withholds(_ point: Point) -> Bool {
        ZoneClearance.verdict(point, circles: circles) != .clear
    }
}
