import Foundation
import TrackexCore

/// An exit from the circle iOS kept monitoring while the process was absent.
public struct WatchdogRegionExit: Sendable {
    public let circle: ZoneCircle
    public let coordinate: Coordinate?

    public init(circle: ZoneCircle, coordinate: Coordinate?) {
        self.circle = circle
        self.coordinate = coordinate
    }
}

/// Region exits wake the app; they never deliver a notification themselves.
@MainActor
public protocol WatchdogRegionMonitoring: Sendable {
    func start(onExit: @escaping @Sendable (WatchdogRegionExit) async -> Void)
    func monitor(_ circle: ZoneCircle)
}

#if os(iOS)
import CoreLocation

/// Uses the circular-region API so the delegate can be attached synchronously during background
/// launch. iOS retains the region across process termination; this manager never stops it on launch.
@MainActor
public final class CoreLocationWatchdogRegionMonitor: NSObject, WatchdogRegionMonitoring, @MainActor CLLocationManagerDelegate {
    private static let identifier = "trackex.watchdog.region"
    private let manager = CLLocationManager()
    private var onExit: (@Sendable (WatchdogRegionExit) async -> Void)?

    public override init() {
        super.init()
        manager.delegate = self
    }

    public func start(onExit: @escaping @Sendable (WatchdogRegionExit) async -> Void) {
        self.onExit = onExit
    }

    public func monitor(_ circle: ZoneCircle) {
        let region = CLCircularRegion(
            center: CLLocationCoordinate2D(latitude: circle.centre.latitude, longitude: circle.centre.longitude),
            radius: min(circle.radiusMetres, manager.maximumRegionMonitoringDistance), identifier: Self.identifier)
        region.notifyOnEntry = false
        region.notifyOnExit = true
        manager.startMonitoring(for: region)
    }

    public func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        guard region.identifier == Self.identifier, let region = region as? CLCircularRegion, let onExit else { return }
        let circle = ZoneCircle(
            centre: Coordinate(latitude: region.center.latitude, longitude: region.center.longitude), radiusMetres: region.radius)
        let coordinate = manager.location.flatMap { location -> Coordinate? in
            guard location.horizontalAccuracy >= 0, abs(location.timestamp.timeIntervalSinceNow) <= 120 else { return nil }
            return Coordinate(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
        }
        Task { await onExit(WatchdogRegionExit(circle: circle, coordinate: coordinate)) }
    }
}
#endif
