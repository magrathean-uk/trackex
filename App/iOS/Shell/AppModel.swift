import Foundation
import Observation
import TrackexCore
import TrackexDiagnostics
import TrackexHubClient
import TrackexTracking
import UIKit

/// Decides the root: onboarding until its last step (`ImportFeature`) was finished, then always the main
/// stack. A pairing lost after that does not send G back to onboarding: `pairingLoss` says why, for a card
/// or sheet over the cached map.
@MainActor @Observable
final class ShellRouter {
    static let finishedKey = "shell.onboardingFinished"
    /// The pin of the paired hub whose certificate no longer matched; cleared by a successful call.
    static let certificateChangedKey = "shell.certificateChangedPin"

    @ObservationIgnored private let readConnection: @Sendable () async -> HubConnectionState
    @ObservationIgnored nonisolated(unsafe) private let defaults: UserDefaults
    private(set) var connection: HubConnectionState?
    private(set) var onboardingFinished: Bool
    private var certificateChangedPin: String?

    /// `connection` reads the pairing with its re-pair flag (`HubClient.connectionState`); without it the
    /// router knows only paired or unpaired from `hub`.
    init(hub: any HubAPI, defaults: UserDefaults, connection: (@Sendable () async -> HubConnectionState)? = nil) {
        if let connection {
            readConnection = connection
        } else {
            readConnection = {
                switch await hub.pairingState() {
                case .unpaired: return .unpaired
                case let .paired(credential): return .paired(credential)
                }
            }
        }
        self.defaults = defaults
        onboardingFinished = defaults.bool(forKey: Self.finishedKey)
        certificateChangedPin = defaults.string(forKey: Self.certificateChangedKey)
    }

    var route: ShellRoute {
        guard connection != nil else { return .loading }
        return onboardingFinished ? .main : .onboarding
    }

    /// `.unpaired` also while a re-pair is required, as `HubClient.pairingState` reports it.
    var pairing: PairingState? {
        switch connection {
        case nil: nil
        case let .paired(credential)?: .paired(credential)
        case .unpaired?, .rePairRequired?: .unpaired
        }
    }

    var isPaired: Bool {
        if case .paired? = pairing { return true }
        return false
    }

    /// Nil while the pairing works (or before the first refresh).
    var pairingLoss: PairingLoss? {
        switch connection {
        case nil: nil
        case .unpaired?: .notPaired
        case .rePairRequired?: .expiredOrRevoked
        case let .paired(credential)?: credential.tlsPin == certificateChangedPin ? .certificateChanged : nil
        }
    }

    func refresh() async { connection = await readConnection() }

    func finishOnboarding() {
        defaults.set(true, forKey: Self.finishedKey)
        onboardingFinished = true
    }

    /// A call to the hub paired with `pin` met another certificate.
    func noteCertificateChanged(pin: String) {
        defaults.set(pin, forKey: Self.certificateChangedKey)
        certificateChangedPin = pin
    }

    /// A call to the hub succeeded, or the pairing was replaced or removed.
    func clearCertificateChanged() {
        defaults.removeObject(forKey: Self.certificateChangedKey)
        certificateChangedPin = nil
    }
}

/// The app shell built once per process: the `AppEnvironment` for the feature entries, the tracking
/// engine, the watchdog wiring, onboarding state, Settings and Diagnostics. `ShellLauncher` builds and
/// starts it from `didFinishLaunching`, or once the store can be opened after a restart.
@MainActor @Observable
final class AppModel {
    /// The model `ShellLauncher` built; every caller runs after `didFinishLaunching` on an unlocked phone.
    static var shared: AppModel { ShellLauncher.shared.requireModel() }

    let identity: BuildIdentity
    @ObservationIgnored let services: AppServices
    @ObservationIgnored let permissions = PermissionRequester()
    @ObservationIgnored let settingsStore: PilotSettingsStore
    @ObservationIgnored private(set) var exitInBackground: ExitInBackground!
    let router: ShellRouter

    private(set) var settings: PilotSettings
    private(set) var outboxStatus: OutboxStatus?
    private(set) var notificationAnswer: PermissionAnswer?
    private(set) var lastFix: Coordinate?
    private(set) var exitArmed = false
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    /// The bearer refresh in flight; pairing and removing the pairing wait for it.
    @ObservationIgnored private var rotation: Task<Void, Never>?
    @ObservationIgnored private var changingPairing = false
    /// True from `launch` until its first flush starts; session events arriving then wait for that flush.
    @ObservationIgnored private var firstFlushPending = false
    @ObservationIgnored private var pendingSessionEvents: [SessionEvents] = []

    private struct SessionEvents {
        let identifier: String
        let completion: @Sendable () -> Void
    }

    var environment: AppEnvironment { services.environment }

    /// Builds the services; throws when the store cannot be opened (for example before the first unlock
    /// after a restart), so `ShellLauncher` can try again.
    static func make() throws -> AppModel {
        let services = try AppServices.make(
            lastFix: { fix in await MainActor.run { ShellLauncher.shared.model?.lastFix = fix } },
            authorizationChanged: { authorization in
                Task { @MainActor in ShellLauncher.shared.model?.checkLocationAccess(authorization) }
            })
        return AppModel(services: services)
    }

    private init(services: AppServices) {
        self.services = services
        identity = services.environment.build
        settingsStore = PilotSettingsStore(defaults: .standard)
        settings = settingsStore.current
        let hub = services.hub
        router = ShellRouter(hub: hub, defaults: .standard, connection: { await hub.connectionState() })
        let log = services.log
        exitInBackground = ExitInBackground(
            record: { [unowned self] in recordSession("exit_in_background", withFix: true) },
            terminate: {
                log.flush()
                kill(getpid(), SIGKILL)
            })
    }

    /// `didFinishLaunching`, background relaunches included: launches every feature entry, starts the
    /// engine once Location was answered, checks the watchdog, flushes the outbox and, when due, refreshes
    /// the hub bearer.
    func launch(reason: LaunchReason) {
        FeatureHost.launchAll(environment)
        if permissions.locationAnswer() != .notAsked { services.engine.start(launch: reason) }
        let watchdog = services.watchdog, location = environment.location, outbox = services.outbox
        Task { await watchdog.appDidLaunch(authorization: location.authorization()) }
        firstFlushPending = true
        Task { await firstFlush() }
        Task {
            await router.refresh()
            await rotateBearerIfDue()
        }
        statusTask = Task { [weak self] in
            for await status in outbox.statusUpdates() {
                guard let self else { return }
                self.outboxStatus = status
            }
        }
    }

    /// Starts recording after onboarding's Location step; does nothing before Location was answered.
    func startTrackingIfAllowed() {
        guard permissions.locationAnswer() != .notAsked else { return }
        services.engine.start(launch: .user)
    }

    /// The app came to the front: restarts a recording that ended, checks location access, retries the
    /// upload queue, then refreshes the pairing and, when due, the hub bearer.
    func sceneBecameActive() {
        exitInBackground.appDidBecomeActive()
        services.engine.recordWake(.foreground)
        if !services.engine.isRunning { startTrackingIfAllowed() }
        checkLocationAccess()
        let outbox = services.outbox
        Task { await outbox.flush(trigger: .relaunch) }
        Task {
            await refreshNotificationAnswer()
            await router.refresh()
            await rotateBearerIfDue()
        }
    }

    func sceneEnteredBackground() { exitInBackground.appDidEnterBackground() }

    /// Location access changed while the app runs (`authorization`), or the app came to the front (nil:
    /// read it now). The watchdog alerts once per episode while tracking cannot run. Skipped until
    /// onboarding is finished, so granting While Using before Always raises no alert.
    func checkLocationAccess(_ authorization: LocationAuthorization? = nil) {
        guard router.onboardingFinished else { return }
        let watchdog = services.watchdog
        let current = authorization ?? environment.location.authorization()
        Task { await watchdog.appDidLaunch(authorization: current) }
    }

    /// A watchdog notification tap: re-arms tracking or opens the Location settings.
    func handleNotificationTap(reason raw: String?) async {
        guard let raw, let reason = WatchdogReason(rawValue: raw) else { return }
        switch await services.watchdog.handleTap(reason) {
        case .rearmTracking: startTrackingIfAllowed()
        case .openLocationSettings: PermissionRequester.openSystemSettings()
        }
    }

    /// `handleEventsForBackgroundURLSession`. Calls `completion` itself when the identifier is not the
    /// uploader's. Events that arrive during a launch wait for the launch's first flush, which hands them
    /// over before it opens the upload session, so the system's completion is installed first.
    func handleBackgroundSession(identifier: String, completion: @escaping @Sendable () -> Void) {
        let events = SessionEvents(identifier: identifier, completion: completion)
        if firstFlushPending {
            pendingSessionEvents.append(events)
        } else {
            Task { await deliver(events) }
        }
    }

    private func firstFlush() async {
        firstFlushPending = false
        let events = pendingSessionEvents
        pendingSessionEvents = []
        for item in events { await deliver(item) }
        await services.outbox.flush(trigger: .relaunch)
    }

    private func deliver(_ events: SessionEvents) async {
        let handled = await services.outbox.handleBackgroundSessionEvents(
            identifier: events.identifier, completionHandler: events.completion)
        if !handled { events.completion() }
    }

    // MARK: Onboarding and pairing

    func isPaired() async -> Bool {
        await router.refresh()
        return router.isPaired
    }

    func refreshNotificationAnswer() async { notificationAnswer = await permissions.notificationAnswer() }

    /// Redeems the invitation; nil on success, else the message to show. Waits for a bearer refresh in
    /// flight, so its reply cannot replace the new pairing.
    func pair(_ invitation: HubInvitation) async -> String? {
        changingPairing = true
        defer { changingPairing = false }
        await rotation?.value
        do {
            _ = try await services.hub.pair(invitation, deviceName: UIDevice.current.name)
        } catch {
            return Self.message(for: error)
        }
        BearerRotation(defaults: .standard).notePaired(at: Date())
        router.clearCertificateChanged()
        await router.refresh()
        let outbox = services.outbox
        Task { await outbox.flush(trigger: .relaunch) }
        return nil
    }

    /// "Pair again": removes the pairing from this phone only, without contacting the hub. The app stays
    /// on the map with `router.pairingLoss == .notPaired`. Nil on success, else the message to show.
    func forgetPairing() async -> String? {
        changingPairing = true
        defer { changingPairing = false }
        await rotation?.value
        do {
            try await services.hub.forgetPairing()
        } catch {
            return "The pairing could not be removed from this iPhone. Try again."
        }
        BearerRotation(defaults: .standard).forget()
        router.clearCertificateChanged()
        await router.refresh()
        return nil
    }

    func finishOnboarding() { router.finishOnboarding() }

    /// Refreshes the hub bearer while paired when `BearerRotation` says it is due, inside a background-time
    /// grant so a suspension does not cut the reply off, then the router. Never while unpaired or while the
    /// pairing is being changed. A refused bearer shows as `.expiredOrRevoked` and another certificate as
    /// `.certificateChanged`; a call that got no usable reply is marked unconfirmed and retried soon.
    private func rotateBearerIfDue() async {
        guard rotation == nil, !changingPairing, case let .paired(credential)? = router.pairing,
              BearerRotation(defaults: .standard).isDue(now: Date()) else { return }
        let task = Task { await rotateBearer(pin: credential.tlsPin) }
        rotation = task
        await task.value
        rotation = nil
    }

    private func rotateBearer(pin: String) async {
        let schedule = BearerRotation(defaults: .standard)
        schedule.noteAttempt(at: Date())
        let hub = services.hub
        let outcome: String
        do {
            try await BackgroundTimeGrant.run(named: "trackex.rotate") { _ = try await hub.rotate() }
            schedule.noteSuccess(at: Date())
            router.clearCertificateChanged()
            outcome = "rotated"
        } catch HubError.pinMismatch {
            router.noteCertificateChanged(pin: pin)
            outcome = "certificate_changed"
        } catch HubError.unauthorized {
            outcome = "refused"
        } catch HubError.notPaired {
            outcome = "not_paired"
        } catch HubError.rejected(_, _, _) {
            outcome = "rejected"
        } catch {
            schedule.noteUnconfirmed()
            outcome = "unconfirmed"
        }
        services.log.record(DiagnosticsEvent(kind: .session, fields: [
            "event": .string("pairing_refresh"), "outcome": .string(outcome)
        ]))
        await router.refresh()
    }

    static func message(for error: any Error) -> String {
        PairingMessage.text(for: error)
    }

    // MARK: Diagnostics

    func update(_ change: (inout PilotSettings) -> Void) {
        let before = settings.contextSettings
        settings = settingsStore.update(change)
        if settings.contextSettings != before { WatchFeature.settingsChanged() }
    }

    func announcePhase(_ phase: Int) {
        update { $0.phase = phase }
        services.log.record(DiagnosticsEvent(kind: .session, fields: [
            "event": .string("phase"), "phase": .int(phase), "mechanism": .string(settings.mode.rawValue.uppercased())
        ]))
    }

    func armExitInBackground() {
        exitInBackground.arm()
        exitArmed = true
    }

    func disarmExitInBackground() {
        exitInBackground.disarm()
        exitArmed = false
    }

    /// For the device checks: stops the engine, which ends the background activity session, the
    /// service session and the significant-change and visit monitoring that would relaunch the app, waits
    /// for its last commit, logs and exits. The watchdog's monitored circle stays registered with iOS.
    func stopRelaunchServicesAndExit() {
        let engine = services.engine, log = services.log
        engine.stop()
        Task {
            await engine.finished()
            recordSession("stop_relaunch_services_exit", withFix: false)
            log.flush()
            exit(0)
        }
    }

    /// The phone's log, then every log file received from the watch, for the share sheet.
    func exportLogs() async throws -> (urls: [URL], watchIncomplete: Bool) {
        let watchLogs = AppServices.watchLogDirectory()
        return try await PilotLogExport.collect(
            request: { try await WatchFeature.requestLogs() },
            phone: { try services.log.exportFile() }, watchDirectory: watchLogs)
    }

    /// Writes the zones file `tools/e2e/day-check.sh` reads and returns its URL for the share sheet.
    func exportZones() async throws -> URL {
        let zones = try await environment.zones.zones()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("zones.json")
        try ZonesExport.data(zones.map(\.circle)).write(to: url, options: .atomic)
        return url
    }

    private func recordSession(_ event: String, withFix: Bool) {
        var fields: [String: DiagnosticsValue] = ["event": .string(event)]
        if withFix, let fix = lastFix {
            fields["lat"] = .double(fix.latitude)
            fields["lon"] = .double(fix.longitude)
        }
        services.log.record(DiagnosticsEvent(kind: .session, fields: fields))
    }
}
