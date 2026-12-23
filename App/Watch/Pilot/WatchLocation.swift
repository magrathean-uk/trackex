import CoreLocation
import Foundation
import TrackexWatchSync

/// Core Location on the watch, driven by the policy's `locationDemand`. No workout session is used anywhere:
/// every demand is a plain background location session (background mode `location`,
/// `allowsBackgroundLocationUpdates`, started in the foreground) with a `CLServiceSession` requiring Always
/// held beside it. No `CLBackgroundActivitySession` (DEC-049): it exists for When-In-Use apps and keeps the
/// location indicator on screen for as long as it is held. With Always authorisation the service session is
/// what keeps `CLLocationUpdate.liveUpdates` (`oneFix` in a background refresh) available while not in use.
///
/// - dormant (A, phone present): 100 m accuracy with a 50 m distance filter, enough to keep the session and
///   the app alive so a stale heartbeat is noticed, and to know where the phone was left.
/// - full: the 10 m tier with no distance filter.
/// - sleeping (inside a zone): full-accuracy updates stop; 100 m accuracy with a 25 m filter only watches
///   for leaving the zone.
@MainActor
final class WatchLocation: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var service: CLServiceSession?
    private(set) var demand: WatchTrackingPolicy.LocationDemand = .none

    var onFix: ((WatchFix) -> Void)?
    var onError: ((String) -> Void)?
    var onAuthorization: ((String) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.activityType = .fitness
    }

    var authorization: String { Self.name(of: manager.authorizationStatus) }

    /// What the watch may do with location now: the authorisation and whether precise location is off.
    var access: LocationAccess {
        LocationAccess(status: authorization, reducedAccuracy: manager.accuracyAuthorization == .reducedAccuracy)
    }

    func requestAuthorization() {
        if manager.authorizationStatus == .notDetermined { manager.requestAlwaysAuthorization() }
    }

    func apply(_ newDemand: WatchTrackingPolicy.LocationDemand) {
        guard newDemand != demand else { return }
        demand = newDemand
        switch newDemand {
        case .none:
            manager.stopUpdatingLocation()
            service?.invalidate()
            service = nil
        case .dormant:
            run(accuracy: kCLLocationAccuracyHundredMeters, distanceFilter: 50)
        case .full:
            run(accuracy: kCLLocationAccuracyNearestTenMeters, distanceFilter: kCLDistanceFilterNone)
        case .sleeping:
            run(accuracy: kCLLocationAccuracyHundredMeters, distanceFilter: 25)
        }
    }

    /// Starts the current demand again, for a session that could not start while the app was in the
    /// background (a location session must be started in the foreground).
    func restartSession() {
        let current = demand
        guard current != .none else { return }
        apply(.none)
        apply(current)
    }

    private func run(accuracy: CLLocationAccuracy, distanceFilter: CLLocationDistance) {
        if service == nil { service = CLServiceSession(authorization: .always) }
        manager.allowsBackgroundLocationUpdates = true
        manager.desiredAccuracy = accuracy
        manager.distanceFilter = distanceFilter
        manager.startUpdatingLocation()
    }

    /// One fix for a background refresh task, or nil after `timeout`.
    static func oneFix(timeout: Duration) async -> WatchFix? {
        await withTaskGroup(of: WatchFix?.self) { group in
            group.addTask {
                do {
                    for try await update in CLLocationUpdate.liveUpdates() {
                        if let location = update.location { return WatchFix(location) }
                    }
                } catch {
                    return nil
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let fixes = locations.map(WatchFix.init)
        MainActor.assumeIsolated {
            for fix in fixes { onFix?(fix) }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        let code = (error as? CLError).map { "cl_\($0.code.rawValue)" } ?? "\(error)"
        MainActor.assumeIsolated { onError?(code) }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = Self.name(of: manager.authorizationStatus)
        MainActor.assumeIsolated { onAuthorization?(status) }
    }

    nonisolated static func name(of status: CLAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: "not_determined"
        case .restricted: "restricted"
        case .denied: "denied"
        case .authorizedAlways: "always"
        case .authorizedWhenInUse: "when_in_use"
        @unknown default: "unknown"
        }
    }
}

/// The location permission as the watch screens show it.
struct LocationAccess: Equatable, Sendable {
    /// `not_determined`, `restricted`, `denied`, `always`, `when_in_use` or `unknown`.
    var status: String
    /// Precise location is off, so fixes are too coarse to record.
    var reducedAccuracy: Bool

    /// Before the first read: nothing is claimed, so an armed watch is not shown as blocked while it launches.
    static let unknown = LocationAccess(status: "unknown", reducedAccuracy: false)

    /// Location is refused: nothing can be recorded until it is allowed in Settings.
    var isDenied: Bool { status == "denied" || status == "restricted" }
}

extension WatchFix {
    init(_ location: CLLocation) {
        let info = location.sourceInformation
        self.init(
            timestamp: location.timestamp,
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            altitude: location.verticalAccuracy < 0 ? nil : location.altitude,
            horizontalAccuracy: location.horizontalAccuracy,
            speed: location.speed,
            course: location.course,
            fromAccessory: info?.isProducedByAccessory ?? false,
            simulated: info?.isSimulatedBySoftware ?? false)
    }
}
