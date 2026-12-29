import Foundation
import TrackexCore

// MARK: Arrivals and stale stay evidence

extension TrackingPipeline {
    /// Opens a stay and stamps its `arrived` marker with the offset at the marker's final time, which can lie
    /// past a clock change after the fix that places it. The device's zone rules apply only when they explain
    /// the fix's own offset; otherwise (travel, or an offset from elsewhere) the fix's offset is kept.
    mutating func openArrival(at sample: LocationSample, time: Date) -> Point {
        var marker = openStay(at: sample, time: time)
        let zone = deviceTimeZone
        guard zone.secondsFromGMT(for: sample.timestamp) / 60 == sample.utcOffsetMinutes else { return marker }
        marker.utcOffsetMinutes = zone.secondsFromGMT(for: marker.timestamp) / 60
        stay?.utcOffsetMinutes = marker.utcOffsetMinutes
        return marker
    }

    /// Whether a fix is too old to say anything about the open stay. Nothing from before the arrival counts, nor
    /// an inside fix of the same time. A departure (inside a zone, or beyond the stay radius) must also be newer
    /// than the latest sighting within the radius.
    func predatesStay(_ point: Point, inside: Bool) -> Bool {
        guard let open = stay else { return false }
        if point.timestamp < open.arrivedAt || (inside && point.timestamp == open.arrivedAt) { return true }
        guard let seen = open.lastSeenAt, point.timestamp <= seen else { return false }
        return inside || point.distance(to: Self.marker(.left, at: open.arrivedAt, place: open)) > Self.stayRadiusMetres
    }
}
