import Foundation
import TrackexCore

/// Where the Zones map's camera hangs: its centre and how far above it, in metres.
public struct ZoneStartView: Equatable, Sendable {
    public var centre: Coordinate
    public var distanceMetres: Double

    public init(centre: Coordinate, distanceMetres: Double) {
        self.centre = centre
        self.distanceMetres = distanceMetres
    }
}

/// Where the Zones map opens when the phone has no location fix (the owner declined, or has not granted it
/// yet). Without one the camera used to hang over 0 N 0 E in mid-Atlantic. The first of these that exists wins:
/// the last recorded point in the history (any point of it is inside the box around the whole history, so the
/// box itself would only be a wider view of the same data), then the device's region.
public enum ZoneStart {
    /// A street-level view, as when there is a fix.
    public static let streetDistance: Double = 1000
    /// The farthest the Zones camera may pull back (`ZoneEditorView.maximumCameraDistance`).
    public static let maximumDistance: Double = 60000

    public static func resolve(
        history: [DayTrack], deviceRegion: ZoneStartView?
    ) -> ZoneStartView? {
        if let last = lastRecorded(in: history) {
            return ZoneStartView(centre: last, distanceMetres: streetDistance)
        }
        return deviceRegion.map {
            ZoneStartView(centre: $0.centre, distanceMetres: min(max($0.distanceMetres, streetDistance), maximumDistance))
        }
    }

    /// The last coordinate of the newest day that has one.
    static func lastRecorded(in history: [DayTrack]) -> Coordinate? {
        for day in history.sorted(by: { $0.date > $1.date }) {
            if let last = day.lines.reversed().lazy.compactMap({ $0.coordinates.last }).first { return last }
        }
        return nil
    }
}
