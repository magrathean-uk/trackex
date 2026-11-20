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
/// launch. iOS retains the regions across process termination; this manager never stops them on launch.
/// It holds two of the app's 20 regions (the zone `CLMonitor` conditions count towards the same limit):
/// the watchdog's leave circle and the engine's pause region (`PauseRegionMonitoring`).
@MainActor
public final class CoreLocationWatchdogRegionMonitor: NSObject, WatchdogRegionMonitoring, PauseRegionMonitoring,
    @MainActor CLLocationManagerDelegate {
    private static let identifier = "trackex.watchdog.region"
    private static let pauseIdentifier = "trackex.pause.region"
    private let manager = CLLocationManager()
    private var onExit: (@Sendable (WatchdogRegionExit) async -> Void)?
    private var onPauseExit: (@MainActor (Coordinate?) -> Void)?

    public override init() {
        super.init()
        manager.delegate = self
    }

    public func start(onExit: @escaping @Sendable (WatchdogRegionExit) async -> Void) {
        self.onExit = onExit
    }

    /// Sets the receiver of the pause region's exits (the engine). Attach it during launch, like `start`.
    public func startPause(onExit: @escaping @MainActor (Coordinate?) -> Void) {
        onPauseExit = onExit
    }

    public func monitor(_ circle: ZoneCircle) {
        startMonitoring(circle, identifier: Self.identifier)
    }

    public func monitorPause(_ circle: ZoneCircle) {
        startMonitoring(circle, identifier: Self.pauseIdentifier)
    }

    public func stopPause() {
        for region in manager.monitoredRegions where region.identifier == Self.pauseIdentifier {
            manager.stopMonitoring(for: region)
        }
    }

    public func monitoredRegions() -> MonitoredRegions {
        let regions = manager.monitoredRegions
        return MonitoredRegions(
            count: regions.count,
            leaveRadiiMetres: regions.compactMap { ($0 as? CLCircularRegion).flatMap { $0.notifyOnExit ? $0.radius : nil } })
    }

    private func startMonitoring(_ circle: ZoneCircle, identifier: String) {
        let region = CLCircularRegion(
            center: CLLocationCoordinate2D(latitude: circle.centre.latitude, longitude: circle.centre.longitude),
            radius: min(circle.radiusMetres, manager.maximumRegionMonitoringDistance), identifier: identifier)
        region.notifyOnEntry = false
        region.notifyOnExit = true
        manager.startMonitoring(for: region)
    }

    public func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        guard let region = region as? CLCircularRegion else { return }
        let coordinate = manager.location.flatMap { location -> Coordinate? in
            guard location.horizontalAccuracy >= 0, abs(location.timestamp.timeIntervalSinceNow) <= 120 else { return nil }
            return Coordinate(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
        }
        switch region.identifier {
        case Self.pauseIdentifier:
            onPauseExit?(coordinate)
        case Self.identifier:
            guard let onExit else { return }
            let circle = ZoneCircle(
                centre: Coordinate(latitude: region.center.latitude, longitude: region.center.longitude),
                radiusMetres: region.radius)
            Task { await onExit(WatchdogRegionExit(circle: circle, coordinate: coordinate)) }
        default:
            return
        }
    }
}
#endif
