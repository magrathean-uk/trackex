#if os(iOS)
import CoreLocation
import Foundation
import Synchronization
import TrackexCore

/// The iOS `LocationSampleSource` (engine v1 M01-T04, zone sleep M03-T04), following Apple's rules
/// for `CLLocationUpdate.liveUpdates` (WWDC23 session 10180, plan evidence section 1, iOS):
///
/// - `beginSessions` creates a `CLBackgroundActivitySession` and a `CLServiceSession` and holds them
///   in the returned handle for the whole recording, and starts significant-change and visit
///   monitoring, which relaunch a terminated app. The shell calls it (through
///   `PhoneTrackingEngine.start`) from `didFinishLaunching`, so a background relaunch recreates both.
///   It also recreates the zone `CLMonitor` by name, which receives the event of a relaunch by a zone
///   exit and clears the conditions a process that ended asleep left behind.
/// - `updates` runs liveUpdates and forwards the significant-change and visit callbacks. Cancelling the
///   consumer stops liveUpdates (the engine does so only for a zone sleep or `stop`).
/// - `waitUntilOutside` watches each zone as a `CLMonitor.CircularGeographicCondition` and returns once
///   every one reports unsatisfied, or earlier when a significant-change or visit fix lies outside
///   every zone by more than its accuracy.
/// - The location manager asks for the 10 m tier (`kCLLocationAccuracyNearestTenMeters`).
/// - Authorisation changes while the process is alive (Always dropped to While Using, Precise Location
///   switched off) reach the shell through `setAuthorizationChangeHandler`, since Core Location does not
///   relaunch an app that lost Always.
public struct CoreLocationSampleSource: LocationSampleSource {
    private let relay: LocationRelay
    private let monitor: SystemMonitor
    private let zoneExits = ZoneExitMonitor()

    @MainActor
    public init() {
        relay = LocationRelay()
        monitor = SystemMonitor(relay: relay)
    }

    public func authorization() -> LocationAuthorization {
        Self.authorization(of: CLLocationManager())
    }

    /// Sets the callback that receives the current authorisation each time Core Location reports a
    /// change (and once when monitoring starts), on the main thread. The shell hands it to the
    /// watchdog, which alerts once per episode. Pass nil to remove it.
    public func setAuthorizationChangeHandler(_ handler: (@Sendable (LocationAuthorization) -> Void)?) {
        relay.setAuthorizationHandler(handler)
    }

    /// Sets the callback for a significant-change or visit event that arrives while no stream is open
    /// (the live stream gave up after an outage and the engine is not running). The shell restarts
    /// recording from it. Pass nil to remove it.
    public func setUnheardEventHandler(_ handler: (@Sendable () -> Void)?) {
        relay.setUnheardHandler(handler)
    }

    static func authorization(of manager: CLLocationManager) -> LocationAuthorization {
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
        let zoneExits = zoneExits
        Task { await zoneExits.prepare() }
        return handle
    }

    public func updates() -> AsyncStream<LocationEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: LocationEvent.self, bufferingPolicy: .bufferingNewest(512))
        let relay = relay
        let subscription = relay.subscribe(continuation)
        let live = Task {
            // Unknown at first, so every new stream reports its first value: a restarted stream must
            // tell a pipeline that was left in a still period when the phone is already moving.
            var stationary: Bool?
            var block: LocationBlock?
            var restarts = LiveRestartPolicy()
            // liveUpdates is meant to run until cancelled. If it ends or throws anyway, say so once (a
            // `session blocked` line) and start it again after a growing pause. After a few restarts with
            // no update it gives up and ends the stream, so the engine reports itself not running; a
            // foreground activation or the watchdog's region-exit restart then starts it again. The
            // engine keeps the sessions, so significant-change and visit monitoring stay registered.
            while !Task.isCancelled {
                do {
                    for try await update in CLLocationUpdate.liveUpdates(.default) {
                        restarts.updateArrived()
                        let newBlock = Self.block(of: update)
                        if newBlock != block, let newBlock { continuation.yield(.blocked(newBlock)) }
                        block = newBlock
                        if update.stationary != stationary {
                            stationary = update.stationary
                            continuation.yield(.stationary(update.stationary))
                        }
                        if let location = update.location { continuation.yield(.sample(LocationSample(location))) }
                    }
                } catch {
                    // Cancellation ends the loop below; any other error is retried.
                }
                guard !Task.isCancelled else { break }
                if block == nil {
                    block = .unavailable
                    continuation.yield(.blocked(.unavailable))
                }
                guard let pause = restarts.nextPause() else { break }
                try? await Task.sleep(for: .seconds(pause))
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in
            live.cancel()
            relay.unsubscribe(subscription)
        }
        return stream
    }

    /// Core Location's own cached last fix, which zones never filter, or nil when it has none. For the
    /// phone's true position when nothing was recorded in this process yet.
    @MainActor
    public func lastKnownPoint() -> Point? {
        monitor.lastLocation.map { TrackingPipeline.point(from: LocationSample($0)) }
    }

    public func waitUntilOutside(_ zones: [ZoneCircle]) async throws {
        guard !zones.isEmpty else { return }
        let zoneExits = zoneExits
        let relay = relay
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await zoneExits.waitUntilOutside(zones) }
            group.addTask { try await Self.waitForFixOutside(zones, relay: relay) }
            _ = try await group.next()
            group.cancelAll()
        }
    }

    /// The backstop: returns once a significant-change or visit fix lies outside every zone by more
    /// than its accuracy.
    private static func waitForFixOutside(_ zones: [ZoneCircle], relay: LocationRelay) async throws {
        let set = ZoneSet(circles: zones)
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

    /// The manager's cached last fix.
    var lastLocation: CLLocation? { manager.location }

    func stop() {
        manager.stopMonitoringSignificantLocationChanges()
        manager.stopMonitoringVisits()
    }
}

/// Forwards the location manager's callbacks to every open stream.
final class LocationRelay: NSObject, CLLocationManagerDelegate, Sendable {
    private let subscribers = Mutex<[UUID: AsyncStream<LocationEvent>.Continuation]>([:])
    private let authorizationHandler = Mutex<(@Sendable (LocationAuthorization) -> Void)?>(nil)

    private let unheardHandler = Mutex<(@Sendable () -> Void)?>(nil)

    func setAuthorizationHandler(_ handler: (@Sendable (LocationAuthorization) -> Void)?) {
        authorizationHandler.withLock { $0 = handler }
    }

    func setUnheardHandler(_ handler: (@Sendable () -> Void)?) {
        unheardHandler.withLock { $0 = handler }
    }

    func subscribe(_ continuation: AsyncStream<LocationEvent>.Continuation) -> UUID {
        let id = UUID()
        subscribers.withLock { $0[id] = continuation }
        return id
    }

    func unsubscribe(_ id: UUID) {
        _ = subscribers.withLock { $0.removeValue(forKey: id) }
    }

    private func broadcast(_ event: LocationEvent) {
        let open = subscribers.withLock { Array($0.values) }
        for continuation in open { continuation.yield(event) }
        if open.isEmpty, let handler = unheardHandler.withLock({ $0 }) { handler() }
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

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard let handler = authorizationHandler.withLock({ $0 }) else { return }
        handler(CoreLocationSampleSource.authorization(of: manager))
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        if (error as? CLError)?.code == .denied { broadcast(.blocked(.denied)) }
    }
}
/// The zone `CLMonitor`. One instance per name may exist, so the source keeps a single one, created on
/// first use; creating it removes the conditions left by a process that ended during a zone sleep.
/// A single task reads its events for the life of the process and hands them to the current waiter.
actor ZoneExitMonitor {
    static let name = MonitorNames.zoneExit

    private var creation: Task<CLMonitor, Never>?
    /// The conditions of the current wait and their last reported state.
    private var watching: [String: CLMonitor.Event.State] = [:]
    private var waiter: CheckedContinuation<Void, any Error>?
    /// Numbers the waits, so a late event of an earlier wait never counts for the current one.
    private var waits = 0

    /// Creates the monitor (and its event reader) unless it exists.
    func prepare() async {
        _ = await monitor()
    }

    /// Adds one circular condition per zone, assumed satisfied, and returns once every one reports
    /// unsatisfied. The conditions are removed when it returns or throws.
    func waitUntilOutside(_ zones: [ZoneCircle]) async throws {
        let monitor = await monitor()
        waits += 1
        let wait = waits
        let ids = zones.indices.map { "sleep\(wait)-zone\($0)" }
        watching = Dictionary(uniqueKeysWithValues: ids.map { ($0, CLMonitor.Event.State.satisfied) })
        for (id, zone) in zip(ids, zones) {
            let centre = CLLocationCoordinate2D(latitude: zone.centre.latitude, longitude: zone.centre.longitude)
            let condition = CLMonitor.CircularGeographicCondition(center: centre, radius: zone.radiusMetres)
            await monitor.add(condition, identifier: id, assuming: .satisfied)
        }
        let outcome: Result<Void, any Error>
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    self.park(continuation)
                }
            } onCancel: {
                Task { await self.resumeWaiter(throwing: CancellationError()) }
            }
            outcome = .success(())
        } catch {
            outcome = .failure(error)
        }
        watching = [:]
        for id in ids { await monitor.remove(id) }
        try outcome.get()
    }

    private func park(_ continuation: CheckedContinuation<Void, any Error>) {
        if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
        } else if watching.values.allSatisfy({ $0 == .unsatisfied }) {
            continuation.resume()
        } else {
            waiter = continuation
        }
    }

    private func resumeWaiter(throwing error: (any Error)? = nil) {
        guard let continuation = waiter else { return }
        waiter = nil
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }

    private func monitor() async -> CLMonitor {
        if let creation { return await creation.value }
        let task = Task { () -> CLMonitor in
            let monitor = await CLMonitor(Self.name)
            for id in await monitor.identifiers { await monitor.remove(id) }
            return monitor
        }
        creation = task
        let monitor = await task.value
        Task { await self.read(monitor) }
        return monitor
    }

    private func read(_ monitor: CLMonitor) async {
        do {
            for try await event in await monitor.events { handle(event.identifier, event.state) }
        } catch {
            // The sequence ends only with the process; a failure leaves the significant-change backstop.
        }
    }

    private func handle(_ identifier: String, _ state: CLMonitor.Event.State) {
        guard watching[identifier] != nil, state == .satisfied || state == .unsatisfied else { return }
        watching[identifier] = state
        if watching.values.allSatisfy({ $0 == .unsatisfied }) { resumeWaiter() }
    }
}
#endif
