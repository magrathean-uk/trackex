import Foundation
import TrackexCore

/// The `Watchdog` seam (interface 9). One alert per episode:
/// - Location off or downgraded: checked on each launch; the episode lasts until Location is restored or the alert is tapped.
/// - Not running while G moves: a leave-circle trigger around the last recorded position that `didRecord` keeps moving.
///   Recording moves it ahead of G, so it fires only when G leaves the circle while nothing is recorded; a still
///   period moves nothing and the trigger never fires. The trigger is not repeating, so it is one alert per episode.
/// Nothing here concerns the watch.
public actor PhoneWatchdog: Watchdog {
    private let centre: any WatchdogNotificationCentre
    private let settings: any WatchdogSettings
    private let log: (any DiagnosticsLog)?
    private let clock: @Sendable () -> Date
    private let episode: any WatchdogEpisodeStore
    private var armedCircle: ZoneCircle?
    private var armedAt = Date.distantPast

    public init(
        centre: any WatchdogNotificationCentre, settings: any WatchdogSettings = DefaultWatchdogSettings(),
        episode: any WatchdogEpisodeStore = InMemoryWatchdogEpisodeStore(),
        log: (any DiagnosticsLog)? = nil, clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.centre = centre
        self.settings = settings
        self.episode = episode
        self.log = log
        self.clock = clock
    }

    public func appDidLaunch(authorization: LocationAuthorization) async {
        guard let reason = Self.reason(for: authorization) else {
            if authorization == .always, episode.isLocationEpisodeOpen() {
                episode.setLocationEpisodeOpen(false)
                await centre.remove(identifiers: [WatchdogIdentifiers.locationAlert])
            }
            return
        }
        guard !episode.isLocationEpisodeOpen() else { return }
        episode.setLocationEpisodeOpen(true)
        record("alert", ["reason": .string(reason.rawValue)])
        await centre.schedule(WatchdogNotification(
            identifier: WatchdogIdentifiers.locationAlert, reason: reason,
            title: "Tracking is off", body: reason == .locationOff
                ? "Location is switched off for trackex. Tap to restore it."
                : "Location is limited for trackex. Tap to restore Always and precise location.",
            trigger: .immediate))
    }

    public func didRecord(_ point: Point) async {
        // Late watch batches must not move the circle back.
        guard point.source == .phone, point.timestamp >= armedAt else { return }
        armedAt = point.timestamp
        let radius = currentRadius()
        if let armed = armedCircle, armed.radiusMetres == radius,
           WatchdogGeometry.distance(armed.centre, point.coordinate) < radius * WatchdogDefaults.moveThresholdFraction {
            return
        }
        let circle = ZoneCircle(centre: point.coordinate, radiusMetres: radius)
        armedCircle = circle
        await centre.schedule(WatchdogNotification(
            identifier: WatchdogIdentifiers.leaveCircle, reason: .notRunningWhileMoving,
            title: "Tracking has stopped", body: "You are on the move but trackex is not recording. Tap to resume.",
            trigger: .leavingCircle(circle)))
    }

    public func handleTap(_ reason: WatchdogReason) async -> WatchdogAction {
        record("rearm", ["reason": .string(reason.rawValue)])
        switch reason {
        case .locationOff, .locationDowngraded:
            episode.setLocationEpisodeOpen(false)
            await centre.remove(identifiers: [WatchdogIdentifiers.locationAlert])
            return .openLocationSettings
        case .notRunningWhileMoving:
            // The next recorded point arms a fresh trigger.
            armedCircle = nil
            await centre.remove(identifiers: [WatchdogIdentifiers.leaveCircle])
            return .rearmTracking
        }
    }

    private static func reason(for authorization: LocationAuthorization) -> WatchdogReason? {
        switch authorization {
        case .denied: .locationOff
        case .whenInUse, .reducedAccuracy: .locationDowngraded
        case .always, .notDetermined: nil
        }
    }

    private func currentRadius() -> Double {
        let requested = settings.leaveRadiusMetres() ?? WatchdogDefaults.leaveRadiusMetres
        return min(WatchdogDefaults.maximumRadiusMetres, max(WatchdogDefaults.minimumRadiusMetres, requested))
    }

    private func record(_ name: String, _ fields: [String: DiagnosticsValue]) {
        var fields = fields
        fields["watchdog"] = .string(name)
        log?.record(DiagnosticsEvent(time: clock(), kind: name == "rearm" ? .rearm : .alert, fields: fields))
    }
}
