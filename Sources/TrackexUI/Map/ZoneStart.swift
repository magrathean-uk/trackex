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
    /// Whether a camera stop at `centre` is the settle on `view`, the resolved start (APP-11): Add Zone Here is ready
    /// only then, so a tap never uses the cross or a cached centre from before the move. Within 2% of the view's
    /// distance, at least 10 m.
    public static func hasSettled(on view: ZoneStartView, centre: Coordinate) -> Bool {
        ZoneGeometry.distance(from: view.centre, to: centre) <= max(view.distanceMetres * 0.02, 10)
    }

    /// Whether a camera stop at `stopAt`, `distanceMetres` above it, readies Add Zone Here while the fallback start
    /// `target` is pending: the settle on `target`, or MapKit following a real fix (`userLocation`) that arrived
    /// while the shell's start was unknown and settling there instead (APP-11).
    public static func isReady(
        stopAt centre: Coordinate, distanceMetres: Double, target: ZoneStartView, userLocation: Coordinate?
    ) -> Bool {
        if hasSettled(on: target, centre: centre) { return true }
        guard let userLocation else { return false }
        return hasSettled(on: ZoneStartView(centre: userLocation, distanceMetres: distanceMetres), centre: centre)
    }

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
