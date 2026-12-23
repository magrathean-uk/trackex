#if os(iOS)
import CoreLocation
import Foundation
import Synchronization
import TrackexCore

/// The iOS `LocationSampleSource` (engine v1 M01-T04, zone sleep M03-T04), following Apple's rules
/// for `CLLocationUpdate.liveUpdates` (WWDC23 session 10180, plan evidence section 1, iOS):
///
/// - `beginSessions` creates a `CLServiceSession` requiring Always and holds it in the returned handle
///   for the whole recording, and starts significant-change and visit monitoring, which relaunch a
///   terminated app. The shell calls it (through `PhoneTrackingEngine.start`) from
///   `didFinishLaunching`, so a background relaunch retakes the session. No `CLBackgroundActivitySession`
///   is held (DEC-049): it exists for When-In-Use apps and shows the location indicator in the Dynamic
///   Island for as long as it is held; with Always, the service session is what keeps liveUpdates and
///   `CLMonitor` events flowing while the app is not in use.
///   It also recreates the zone `CLMonitor` by name, which receives the event of a relaunch by a zone
///   exit and clears the conditions a process that ended asleep left behind.
/// - `updates` runs liveUpdates and forwards the significant-change and visit callbacks, as a closeable
///   subscription: `finishProducing` stops liveUpdates and the relay feed while the engine still drains
///   what the stream already buffered (N22). The buffer keeps its 512-event capacity; overflow is counted.
/// - `waitUntilOutside` watches each zone as a `CLMonitor.CircularGeographicCondition` and returns once
///   every one has reported unsatisfied for the exit dwell, or earlier when a significant-change, visit
///   or requested fix lies outside every zone by more than its accuracy and the exit margin
///   (`ZoneExitHysteresis`). A tentative exit requests one fix; a fix clearly inside a zone cancels it. Each wait
///   owns its conditions (`ZoneExitMonitor`) and its own relay subscription for that fallback; the two
///   race (`ZoneExitRace`), and a condition beyond the monitoring budget leaves the fallback alone.
/// - liveUpdates runs with `.default`: CLLocationUpdate has no accuracy or distance-filter setting, so
///   no accuracy tier is applied to the moving stream (TRK-7); the pipeline spaces and filters fixes.
///   The 10 m `desiredAccuracy` on the location manager only concerns its significant-change and visit callbacks.
/// - Authorisation changes while the process is alive (Always dropped to While Using, Precise Location
///   switched off) reach the shell through `setAuthorizationChangeHandler`, since Core Location does not
///   relaunch an app that lost Always.
public struct CoreLocationSampleSource: LocationSampleSource {
    private let relay: LocationRelay
    private let monitor: SystemMonitor
    private let zoneExits: ZoneExitMonitor

    @MainActor
    public init() {
        relay = LocationRelay()
        let monitor = SystemMonitor(relay: relay)
        self.monitor = monitor
        zoneExits = ZoneExitMonitor(backend: CLMonitorBackend(), onTentativeExit: {
            Task { @MainActor in monitor.requestFix() }
        })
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

    /// Sets the callback for a significant-change or visit event that arrives while nothing is subscribed:
    /// no stream is open (the live stream gave up after an outage, or a stream was sealed for a zone sleep
    /// whose fallback has not subscribed yet). It carries the event's fix and the relay's subscription
    /// epoch; the shell hands it to `PhoneTrackingEngine.recover(unheard:)`. Pass nil to remove it.
    public func setUnheardEventHandler(_ handler: (@Sendable (UnheardLocationEvent) -> Void)?) {
        relay.setUnheardHandler(handler)
    }

    @MainActor
    public func stop() async {
        setAuthorizationChangeHandler(nil)
        setUnheardEventHandler(nil)
        monitor.stop()
        await zoneExits.stop()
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
        let service = CLServiceSession(authorization: .always)
        monitor.start()
        let zoneExits = zoneExits
        Task { await zoneExits.prepare() }
        return HeldLocationSessions([service.invalidate, monitor.stop])
    }

    public func updates() -> LocationSubscription {
        let (stream, raw) = AsyncStream.makeStream(of: LocationEvent.self, bufferingPolicy: .bufferingNewest(512))
        let continuation = CountingContinuation(raw)
        let relay = relay
        let (subscription, epoch) = relay.subscribe(continuation)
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
        let finish: @Sendable () -> Void = {
            relay.unsubscribe(subscription)
            continuation.finish()
            live.cancel()
        }
        raw.onTermination = { _ in
            live.cancel()
            relay.unsubscribe(subscription)
        }
        return LocationSubscription(
            stream: stream, finishProducing: finish, overflow: { continuation.dropped }, epoch: epoch)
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
        try await ZoneExitRace.firstExit(
            monitor: { try await zoneExits.waitUntilOutside(zones) },
            fallback: { try await Self.waitForFixOutside(zones, relay: relay, exits: zoneExits) })
    }

    /// The backstop: returns once a significant-change, visit or requested fix confirms the exit
    /// (`ZoneExitHysteresis.confirmsExit`); one clearly inside a zone cancels the monitor's tentative exit.
    private static func waitForFixOutside(
        _ zones: [ZoneCircle], relay: LocationRelay, exits: ZoneExitMonitor
    ) async throws {
        let (stream, raw) = AsyncStream.makeStream(of: LocationEvent.self, bufferingPolicy: .bufferingNewest(16))
        let subscription = relay.subscribe(CountingContinuation(raw)).id
        defer { relay.unsubscribe(subscription) }
        for await event in stream {
            let sample: LocationSample
            switch event {
            case .sample(let fix), .visit(_, let fix): sample = fix
            default: continue
            }
            if ZoneExitHysteresis.confirmsExit(sample, from: zones) { return }
            await exits.noteFallback(event, in: zones, now: Date())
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

/// Owns the `CLLocationManager` behind significant-change and visit monitoring. Created on the main
/// thread, so its delegate callbacks arrive on the main run loop.
@MainActor
final class SystemMonitor {
    private let manager = CLLocationManager()

    init(relay: LocationRelay) {
        manager.delegate = relay
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        // The default, stated because the app has Always authorisation and nothing may show
        // permanently in the Dynamic Island (DEC-049).
        manager.showsBackgroundLocationIndicator = false
    }

    func start() {
        manager.startMonitoringSignificantLocationChanges()
        manager.startMonitoringVisits()
    }

    /// One fix for a tentative zone exit; it arrives through the relay like a significant change.
    func requestFix() {
        manager.requestLocation()
    }

    /// The manager's cached last fix.
    var lastLocation: CLLocation? { manager.location }

    func stop() {
        manager.stopMonitoringSignificantLocationChanges()
        manager.stopMonitoringVisits()
    }
}

/// Forwards the location manager's callbacks to every open subscription. Each subscription gets the next
/// epoch; an event nobody hears goes to the unheard handler with the epoch it was observed at.
final class LocationRelay: NSObject, CLLocationManagerDelegate, Sendable {
    private struct Subscribers {
        var open: [UUID: CountingContinuation] = [:]
        var epoch = 0
    }

    private let subscribers = Mutex(Subscribers())
    private let authorizationHandler = Mutex<(@Sendable (LocationAuthorization) -> Void)?>(nil)

    private let unheardHandler = Mutex<(@Sendable (UnheardLocationEvent) -> Void)?>(nil)

    func setAuthorizationHandler(_ handler: (@Sendable (LocationAuthorization) -> Void)?) {
        authorizationHandler.withLock { $0 = handler }
    }

    func setUnheardHandler(_ handler: (@Sendable (UnheardLocationEvent) -> Void)?) {
        unheardHandler.withLock { $0 = handler }
    }

    func subscribe(_ continuation: CountingContinuation) -> (id: UUID, epoch: Int) {
        let id = UUID()
        let epoch = subscribers.withLock { state in
            state.epoch += 1
            state.open[id] = continuation
            return state.epoch
        }
        return (id, epoch)
    }

    func unsubscribe(_ id: UUID) {
        _ = subscribers.withLock { $0.open.removeValue(forKey: id) }
    }

    private func broadcast(_ event: LocationEvent) {
        let (open, epoch) = subscribers.withLock { (Array($0.open.values), $0.epoch) }
        for continuation in open { continuation.yield(event) }
        guard open.isEmpty, let handler = unheardHandler.withLock({ $0 }) else { return }
        handler(UnheardLocationEvent(event: event, epoch: epoch))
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
/// Wraps a stream continuation: once `finish` is called nothing more is admitted, and every event the
/// full buffer dropped is counted.
final class CountingContinuation: Sendable {
    private let continuation: AsyncStream<LocationEvent>.Continuation
    private let state = Mutex<(sealed: Bool, dropped: Int)>((false, 0))

    init(_ continuation: AsyncStream<LocationEvent>.Continuation) { self.continuation = continuation }

    var dropped: Int { state.withLock { $0.dropped } }

    func yield(_ event: LocationEvent) {
        state.withLock { state in
            guard !state.sealed else { return }
            if case .dropped = continuation.yield(event) { state.dropped += 1 }
        }
    }

    func finish() {
        state.withLock { $0.sealed = true }
        continuation.finish()
    }
}

/// The zone `CLMonitor`. One instance per name may exist, so the source keeps a single one, created on
/// first use; creating it removes the conditions left by a process that ended during a zone sleep.
actor CLMonitorBackend: ZoneMonitorBackend {
    private var monitor: CLMonitor?
    private var reader: Task<Void, Never>?

    func open() async -> AsyncStream<ZoneConditionEvent> {
        // One instance per name may exist: a monitor whose events ended goes before the next one is made.
        await close()
        let monitor = await CLMonitor(MonitorNames.zoneExit)
        for id in await monitor.identifiers { await monitor.remove(id) }
        self.monitor = monitor
        return AsyncStream { continuation in
            let reader = Task {
                do {
                    for try await event in await monitor.events {
                        let state = event.conditionLimitExceeded ? .limitExceeded : Self.state(event.state)
                        continuation.yield(ZoneConditionEvent(identifier: event.identifier, state: state))
                    }
                } catch {}
                continuation.finish()
            }
            self.reader = reader
            continuation.onTermination = { _ in reader.cancel() }
        }
    }

    func add(_ circle: ZoneCircle, identifier: String) async {
        let centre = CLLocationCoordinate2D(latitude: circle.centre.latitude, longitude: circle.centre.longitude)
        let condition = CLMonitor.CircularGeographicCondition(center: centre, radius: circle.radiusMetres)
        await monitor?.add(condition, identifier: identifier, assuming: .satisfied)
    }

    func remove(_ identifier: String) async {
        await monitor?.remove(identifier)
    }

    func close() async {
        reader?.cancel()
        await reader?.value
        reader = nil
        if let monitor {
            for id in await monitor.identifiers { await monitor.remove(id) }
        }
        monitor = nil
    }

    private static func state(_ state: CLMonitor.Event.State) -> ZoneConditionState {
        switch state {
        case .satisfied: .satisfied
        case .unsatisfied: .unsatisfied
        default: .unknown
        }
    }
}
#endif
