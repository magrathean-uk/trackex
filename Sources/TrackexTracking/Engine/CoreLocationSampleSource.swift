#if os(iOS)
import CoreLocation
import Foundation
import Synchronization
import TrackexCore

/// The iOS `LocationSampleSource` (engine v1, M01-T04), following Apple's rules for
/// `CLLocationUpdate.liveUpdates` (WWDC23 session 10180, plan evidence section 1, iOS):
///
/// - `beginSessions` creates a `CLBackgroundActivitySession` and a `CLServiceSession` and holds them
///   in the returned handle for the whole recording, and starts significant-change and visit
///   monitoring, which relaunch a terminated app. The shell calls it (through
///   `PhoneTrackingEngine.start`) from `didFinishLaunching`, so a background relaunch recreates both.
/// - `updates` runs liveUpdates and forwards the significant-change and visit callbacks. Updates are
///   never stopped while recording, so movement relaunches the app.
/// - The location manager asks for the 10 m tier (`kCLLocationAccuracyNearestTenMeters`).
public struct CoreLocationSampleSource: LocationSampleSource {
    private let relay: LocationRelay
    private let monitor: SystemMonitor

    @MainActor
    public init() {
        relay = LocationRelay()
        monitor = SystemMonitor(relay: relay)
    }

    public func authorization() -> LocationAuthorization {
        let manager = CLLocationManager()
        switch manager.authorizationStatus {
        case .notDetermined: return .notDetermined
        case .denied, .restricted: return .denied
        case .authorizedWhenInUse, .authorizedAlways:
            if manager.accuracyAuthorization == .reducedAccuracy { return .reducedAccuracy }
            return manager.authorizationStatus == .authorizedAlways ? .always : .whenInUse
        @unknown default: return .notDetermined
        }
    }

    @MainActor
    public func beginSessions() -> any LocationSessionHandle {
        let handle = CoreLocationSessions(
            background: CLBackgroundActivitySession(),
            service: CLServiceSession(authorization: .always),
            monitor: monitor)
        monitor.start()
        return handle
    }

    public func updates() -> AsyncStream<LocationEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: LocationEvent.self, bufferingPolicy: .bufferingNewest(512))
        let relay = relay
        let subscription = relay.subscribe(continuation)
        let live = Task {
            var stationary = false
            var block: LocationBlock?
            do {
                for try await update in CLLocationUpdate.liveUpdates(.default) {
                    let newBlock = Self.block(of: update)
                    if newBlock != block, let newBlock { continuation.yield(.blocked(newBlock)) }
                    block = newBlock
                    if update.stationary != stationary {
                        stationary = update.stationary
                        continuation.yield(.stationary(stationary))
                    }
                    if let location = update.location { continuation.yield(.sample(LocationSample(location))) }
                }
            } catch {
                // liveUpdates throws only on cancellation; the stream ends below either way.
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in
            live.cancel()
            relay.unsubscribe(subscription)
        }
        return stream
    }

    /// Engine v1 never calls this; zone sleep arrives with engine v2 (M03-T04). It returns once a
    /// significant-change or visit fix lies outside every zone by more than its accuracy.
    public func waitUntilOutside(_ zones: [ZoneCircle]) async throws {
        let set = ZoneSet(circles: zones)
        guard !set.isEmpty else { return }
        let (stream, continuation) = AsyncStream.makeStream(of: LocationEvent.self, bufferingPolicy: .bufferingNewest(16))
        let subscription = relay.subscribe(continuation)
        defer { relay.unsubscribe(subscription) }
        for await event in stream {
            let sample: LocationSample
            switch event {
            case .sample(let fix), .visit(_, let fix): sample = fix
            default: continue
            }
            let point = TrackingPipeline.point(from: sample)
            if let gap = set.distanceToEdge(point), gap > max(sample.horizontalAccuracy, 0) { return }
        }
        throw CancellationError()
    }

    private static func block(of update: CLLocationUpdate) -> LocationBlock? {
        if update.authorizationDenied || update.authorizationDeniedGlobally || update.authorizationRestricted {
            return .denied
        }
        if update.accuracyLimited { return .reducedAccuracy }
        if update.locationUnavailable || update.insufficientlyInUse { return .unavailable }
        return nil
    }
}

extension LocationSample {
    init(_ location: CLLocation) {
        self.init(
            timestamp: location.timestamp,
            utcOffsetMinutes: TimeZone.current.secondsFromGMT(for: location.timestamp) / 60,
            latitude: location.coordinate.latitude, longitude: location.coordinate.longitude,
            altitude: location.verticalAccuracy >= 0 ? location.altitude : nil,
            horizontalAccuracy: location.horizontalAccuracy, speed: location.speed, course: location.course,
            isSimulated: location.sourceInformation?.isSimulatedBySoftware ?? false)
    }

    init(_ visit: CLVisit, at time: Date) {
        self.init(
            timestamp: time, utcOffsetMinutes: TimeZone.current.secondsFromGMT(for: time) / 60,
            latitude: visit.coordinate.latitude, longitude: visit.coordinate.longitude, altitude: nil,
            horizontalAccuracy: visit.horizontalAccuracy, speed: -1, course: -1)
    }
}

/// The sessions one recording holds; invalidating them also stops the relaunch monitoring.
@MainActor
final class CoreLocationSessions: LocationSessionHandle {
    private var background: CLBackgroundActivitySession?
    private var service: CLServiceSession?
    private let monitor: SystemMonitor

    init(background: CLBackgroundActivitySession, service: CLServiceSession, monitor: SystemMonitor) {
        self.background = background
        self.service = service
        self.monitor = monitor
    }

    func invalidate() {
        background?.invalidate()
        background = nil
        service?.invalidate()
        service = nil
        monitor.stop()
    }
}

/// Owns the `CLLocationManager` behind significant-change and visit monitoring. Created on the main
/// thread, so its delegate callbacks arrive on the main run loop.
@MainActor
final class SystemMonitor {
    private let manager = CLLocationManager()

    init(relay: LocationRelay) {
        manager.delegate = relay
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
    }

    func start() {
        manager.startMonitoringSignificantLocationChanges()
        manager.startMonitoringVisits()
    }

    func stop() {
        manager.stopMonitoringSignificantLocationChanges()
        manager.stopMonitoringVisits()
    }
}

/// Forwards the location manager's callbacks to every open stream.
final class LocationRelay: NSObject, CLLocationManagerDelegate, Sendable {
    private let subscribers = Mutex<[UUID: AsyncStream<LocationEvent>.Continuation]>([:])

    func subscribe(_ continuation: AsyncStream<LocationEvent>.Continuation) -> UUID {
        let id = UUID()
        subscribers.withLock { $0[id] = continuation }
        return id
    }

    func unsubscribe(_ id: UUID) {
        _ = subscribers.withLock { $0.removeValue(forKey: id) }
    }

    private func broadcast(_ event: LocationEvent) {
        for continuation in subscribers.withLock({ Array($0.values) }) { continuation.yield(event) }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        for location in locations { broadcast(.sample(LocationSample(location))) }
    }

    func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        if visit.departureDate == .distantFuture {
            broadcast(.visit(.arrived, LocationSample(visit, at: visit.arrivalDate)))
        } else {
            broadcast(.visit(.left, LocationSample(visit, at: visit.departureDate)))
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        if (error as? CLError)?.code == .denied { broadcast(.blocked(.denied)) }
    }
}
#endif
