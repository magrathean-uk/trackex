import TrackexCore

/// Where the day was at the moment a finger reads on the speed chart, for one mark on the Day map.
public struct DayScrubPlace: Sendable, Hashable {
    public let coordinate: Coordinate
    /// What the mark must keep clear of: the zones, and the deleted areas that apply to this point.
    let keepClear: [ZoneCircle]

    /// Nil inside a zone or deleted area: the map draws nothing there, so the chart must not point at it either.
    init?(_ point: Point, zones: [ZoneCircle], areas: [PurgedArea]) {
        let circles = zones + areas.filter { point.timestamp < $0.deletedAt }.map(\.circle)
        guard !ZoneSet(circles: circles).contains(point.coordinate) else { return nil }
        coordinate = point.coordinate
        keepClear = circles
    }
}

#if os(iOS) || os(macOS)
import MapKit

extension DayScrubPlace {
    /// Whether a mark reaching `radius` map points from the place stays out of every circle, by the rule of the trip
    /// marks: a mark that would touch the edge of a zone is left out, never cut.
    public func isClear(radius: Double) -> Bool {
        let projection = MapPointProjection(origin: MKMapRect.world.origin)
        return DayTripMarks.clear(
            projection.point(for: coordinate), radius: CGFloat(radius), of: keepClear, projection: projection)
    }
}
#endif
