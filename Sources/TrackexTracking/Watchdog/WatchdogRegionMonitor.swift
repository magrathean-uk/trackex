import Foundation
import TrackexCore

/// Core Location's fix at a region exit, with its time and accuracy, so the watchdog can judge it.
public struct WatchdogFix: Sendable, Hashable {
    public let coordinate: Coordinate
    public let horizontalAccuracy: Double
    public let timestamp: Date

    public init(coordinate: Coordinate, horizontalAccuracy: Double, timestamp: Date) {
        self.coordinate = coordinate
        self.horizontalAccuracy = horizontalAccuracy
        self.timestamp = timestamp
    }
}

/// An exit from the circle iOS kept monitoring while the process was absent.
public struct WatchdogRegionExit: Sendable {
    public let circle: ZoneCircle
    /// The location manager's last fix, if it had one with a valid accuracy; possibly stale.
    public let fix: WatchdogFix?

    public init(circle: ZoneCircle, fix: WatchdogFix?) {
        self.circle = circle
        self.fix = fix
    }

    /// The fix's coordinate when it is at most `PhoneWatchdog.freshSeconds` old.
    func freshCoordinate(now: Date) -> Coordinate? {
        guard let fix, abs(now.timeIntervalSince(fix.timestamp)) <= PhoneWatchdog.freshSeconds else { return nil }
        return fix.coordinate
    }
}

/// Region exits wake the app; they never deliver a notification themselves. Exits arrive synchronously on
/// the main actor, so the watchdog decides with the engine in one turn.
@MainActor
public protocol WatchdogRegionMonitoring: Sendable {
    func start(onExit: @escaping @MainActor (WatchdogRegionExit) -> Void)
    func monitor(_ circle: ZoneCircle)
    /// Asks for one fix, to centre the circle on when an exit came without one. Not called back when none arrives.
    func requestFix(_ onFix: @escaping @MainActor (WatchdogFix) -> Void)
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
    /// Receives a line for each region Core Location refuses to monitor and each requested fix it cannot give.
    public var log: (any DiagnosticsLog)?
    private var onExit: (@MainActor (WatchdogRegionExit) -> Void)?
    private var onPauseExit: (@MainActor (Coordinate?) -> Void)?
    private var onRequestedFix: (@MainActor (WatchdogFix) -> Void)?

    public override init() {
        super.init()
        manager.delegate = self
    }

    public func start(onExit: @escaping @MainActor (WatchdogRegionExit) -> Void) {
        self.onExit = onExit
    }

    /// Sets the receiver of the pause region's exits (the engine). Attach it during launch, like `start`.
    public func startPause(onExit: @escaping @MainActor (Coordinate?) -> Void) {
        onPauseExit = onExit
    }

    public func monitor(_ circle: ZoneCircle) {
        startMonitoring(circle, identifier: Self.identifier)
    }

    public func requestFix(_ onFix: @escaping @MainActor (WatchdogFix) -> Void) {
        onRequestedFix = onFix
        // Fine enough for a circle of hundreds of metres, and quicker than the best accuracy.
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.requestLocation()
    }

    public func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let onFix = onRequestedFix, let fix = locations.last.flatMap(Self.fix) else { return }
        onRequestedFix = nil
        onFix(fix)
    }

    /// `requestLocation` requires this method. Without a fix the circle stays where it was.
    public func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        guard onRequestedFix != nil else { return }
        onRequestedFix = nil
        log?.record(DiagnosticsEvent(kind: .session, fields: [
            "state": .string("region_fix_failed"), "code": .int((error as NSError).code)
        ]))
    }

    private nonisolated static func fix(_ location: CLLocation) -> WatchdogFix? {
        guard location.horizontalAccuracy >= 0 else { return nil }
        return WatchdogFix(
            coordinate: Coordinate(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude),
            horizontalAccuracy: location.horizontalAccuracy, timestamp: location.timestamp)
    }

    public func monitorPause(_ circle: ZoneCircle) {
        startMonitoring(circle, identifier: Self.pauseIdentifier)
    }

    public func stopPause() {
        for region in manager.monitoredRegions where region.identifier == Self.pauseIdentifier {
            manager.stopMonitoring(for: region)
        }
    }

    public func stop() {
        onExit = nil
        onPauseExit = nil
        onRequestedFix = nil
        for region in manager.monitoredRegions where [Self.identifier, Self.pauseIdentifier].contains(region.identifier) {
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

    /// Core Location refused a region: the log names its role and the error's code, never a centre.
    public func locationManager(
        _ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?, withError error: any Error
    ) {
        let role = switch region?.identifier ?? "" {
        case Self.identifier: "watchdog"
        case Self.pauseIdentifier: "pause"
        default: "unknown"
        }
        log?.record(DiagnosticsEvent(kind: .session, fields: [
            "state": .string("region_failed"), "region": .string(role), "code": .int((error as NSError).code)
        ]))
    }

    public func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        guard let region = region as? CLCircularRegion else { return }
        let fix = manager.location.flatMap(Self.fix)
        switch region.identifier {
        case Self.pauseIdentifier:
            let fresh = fix.flatMap { abs($0.timestamp.timeIntervalSinceNow) <= 120 ? $0.coordinate : nil }
            onPauseExit?(fresh)
        case Self.identifier:
            guard let onExit else { return }
            let circle = ZoneCircle(
                centre: Coordinate(latitude: region.center.latitude, longitude: region.center.longitude),
                radiusMetres: region.radius)
            onExit(WatchdogRegionExit(circle: circle, fix: fix))
        default:
            return
        }
    }
}
#endif
