import Foundation
import TrackexCore

/// Phone-only watchdog: region exits first check health, then try a silent restart. Only a failed
/// restart alerts, once per persisted episode. A new recorded phone point ends that episode.
public actor PhoneWatchdog: Watchdog {
    private let centre: any WatchdogNotificationCentre
    private let settings: any WatchdogSettings
    private let log: (any DiagnosticsLog)?
    private let clock: @Sendable () -> Date
    private let episode: any WatchdogEpisodeStore
    private let regionMonitor: (any WatchdogRegionMonitoring)?
    private let recentPoint: @Sendable () async -> Date?
    private let engineRunning: @Sendable () async -> Bool
    private let restart: @Sendable () async -> Void
    private let wait: @Sendable (Duration) async throws -> Void
    private let holdTime: @Sendable (@Sendable () async -> Void) async -> Void
    private var armedCircle: ZoneCircle?
    private var lastPoint: Point?
    private var checkingExit = false
    private var recovery: (id: UUID, circle: ZoneCircle)?
    private var recoveryTask: Task<Void, Never>?

    public init(
        centre: any WatchdogNotificationCentre, settings: any WatchdogSettings = DefaultWatchdogSettings(),
        episode: any WatchdogEpisodeStore = InMemoryWatchdogEpisodeStore(),
        regionMonitor: (any WatchdogRegionMonitoring)? = nil,
        recentPoint: @escaping @Sendable () async -> Date? = { nil },
        engineRunning: @escaping @Sendable () async -> Bool = { false },
        restart: @escaping @Sendable () async -> Void = {},
        log: (any DiagnosticsLog)? = nil, clock: @escaping @Sendable () -> Date = { Date() },
        wait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        holdTime: @escaping @Sendable (@Sendable () async -> Void) async -> Void = { await $0() }
    ) {
        self.centre = centre
        self.settings = settings
        self.episode = episode
        self.regionMonitor = regionMonitor
        self.recentPoint = recentPoint
        self.engineRunning = engineRunning
        self.restart = restart
        self.log = log
        self.clock = clock
        self.wait = wait
        self.holdTime = holdTime
    }

    public func appDidLaunch(authorization: LocationAuthorization) async {
        // Build 3 could leave either a pending location trigger or an already delivered alert.
        await centre.remove(identifiers: [WatchdogIdentifiers.leaveCircle])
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
        // Watch batches, old retries and duplicates cannot re-arm an episode.
        guard point.source == .phone else { return }
        let persisted = await recentPoint()
        let previous = [persisted, lastPoint?.timestamp].compactMap { $0 }.max()
        guard previous.map({ point.timestamp > $0 }) ?? true else { return }
        lastPoint = point
        if let recovery {
            self.recovery = nil
            recoveryTask?.cancel()
            record("self_restarted", ["distance_m": .double(WatchdogGeometry.distance(recovery.circle.centre, point.coordinate))])
        }
        // Only an open episode has an alert to take back.
        if episode.isStoppedEpisodeOpen() {
            episode.setStoppedEpisodeOpen(false)
            await centre.remove(identifiers: [WatchdogIdentifiers.stoppedAlert])
        }
        let radius = currentRadius()
        if let armed = armedCircle, armed.radiusMetres == radius,
           WatchdogGeometry.distance(armed.centre, point.coordinate) < radius * WatchdogDefaults.moveThresholdFraction {
            return
        }
        await recenter(point.coordinate)
    }

    /// Called only by the region monitor, including after an iOS background relaunch.
    public func regionDidExit(_ event: WatchdogRegionExit) async {
        guard !checkingExit, recovery == nil, !episode.isStoppedEpisodeOpen() else { return }
        checkingExit = true
        let probed = await recentPoint()
        let running = await engineRunning()
        let recordedAt = [probed, lastPoint?.timestamp].compactMap { $0 }.max()
        let age = recordedAt.map { max(0, clock().timeIntervalSince($0)) }
        if running || age.map({ $0 <= 120 }) == true {
            let fields: [String: DiagnosticsValue] = [
                "seconds_since_last_point": age.map(DiagnosticsValue.double) ?? .string("unknown")
            ]
            record("suppressed", fields)
            await recenter(event.coordinate ?? lastPoint?.coordinate ?? event.circle.centre)
            checkingExit = false
            return
        }
        let id = UUID()
        recovery = (id, event.circle)
        await restart()
        checkingExit = false
        // The restart may already have committed a point while this actor was suspended.
        guard recovery?.id == id else { return }
        let wait = wait
        let task = Task {
            do { try await wait(.seconds(60)) } catch { return }
            guard !Task.isCancelled else { return }
            await self.recoveryExpired(id)
        }
        recoveryTask = task
        // iOS may suspend the app during the wait, which would stop the alert posting; `holdTime` keeps
        // a background task open until the wait is over (the app passes `BackgroundTimeGrant`).
        await holdTime { await task.value }
    }

    public func handleTap(_ reason: WatchdogReason) async -> WatchdogAction {
        record("rearm", ["reason": .string(reason.rawValue)])
        switch reason {
        case .locationOff, .locationDowngraded:
            episode.setLocationEpisodeOpen(false)
            await centre.remove(identifiers: [WatchdogIdentifiers.locationAlert])
            return .openLocationSettings
        case .notRunningWhileMoving:
            // Tapping retries recording, but only a recorded point ends a failed episode.
            await centre.remove(identifiers: [WatchdogIdentifiers.leaveCircle, WatchdogIdentifiers.stoppedAlert])
            return .rearmTracking
        }
    }

    private func recoveryExpired(_ id: UUID) async {
        guard recovery?.id == id else { return }
        recovery = nil
        episode.setStoppedEpisodeOpen(true)
        record("alert", ["reason": .string(WatchdogReason.notRunningWhileMoving.rawValue)])
        await centre.schedule(WatchdogNotification(
            identifier: WatchdogIdentifiers.stoppedAlert, reason: .notRunningWhileMoving,
            title: "Tracking has stopped", body: "You are on the move but trackex is not recording. Tap to resume.",
            trigger: .immediate))
    }

    private func recenter(_ coordinate: Coordinate) async {
        let circle = ZoneCircle(centre: coordinate, radiusMetres: currentRadius())
        armedCircle = circle
        await regionMonitor?.monitor(circle)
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
        let kind: DiagnosticsKind = name == "rearm" ? .rearm : (name == "alert" ? .alert : .wake)
        log?.record(DiagnosticsEvent(time: clock(), kind: kind, fields: fields))
    }
}
