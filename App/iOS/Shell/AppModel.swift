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
    @ObservationIgnored private let log: (any DiagnosticsLog)?

    /// `connection` reads the pairing with its re-pair flag (`HubClient.connectionState`); without it the
    /// router knows only paired or unpaired from `hub`.
    init(hub: any HubAPI, defaults: UserDefaults, connection: (@Sendable () async -> HubConnectionState)? = nil,
         log: (any DiagnosticsLog)? = nil) {
        self.log = log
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

    func refresh() async {
        let previous = connection
        let next = await readConnection()
        connection = next
        guard Self.stateName(previous) != Self.stateName(next) else { return }
        log?.record(DiagnosticsEvent(kind: .session, fields: [
            "event": .string("pairing_state"), "state": .string(Self.stateName(next)),
            "previous": .string(Self.stateName(previous))
        ]))
    }

    /// Short fixed words only: no credential field reaches the log.
    private static func stateName(_ connection: HubConnectionState?) -> String {
        switch connection {
        case nil: "unknown"
        case .unpaired?: "unpaired"
        case .paired?: "paired"
        case .rePairRequired?: "re_pair_required"
        }
    }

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
    /// False only on a fresh install waiting for its zones (DEC-062): tracking, watch zones and imports wait.
    var zonesSettled: Bool
    /// A confirmed runtime stop (open stopped episode, no zone sleep): badge and "Recording is paused".
    var runtimeStopped = false
    /// A stop notification tap: the tabs show Settings at the tracking card, ahead of restored navigation.
    var settingsFocusPending = false
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private var unlockObserver: (any NSObjectProtocol)?
    /// The bearer refresh in flight; pairing and removing the pairing wait for it.
    @ObservationIgnored var rotation: Task<Void, Never>?
    @ObservationIgnored var changingPairing = false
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
                Task { @MainActor in
                    ShellLauncher.shared.model?.checkLocationAccess(authorization, trigger: "authorization_change")
                }
            },
            relaunchEvent: { event in Task { @MainActor in ShellLauncher.shared.model?.reviveTracking(event) } })
        return AppModel(services: services)
    }

    private init(services: AppServices) {
        self.services = services
        identity = services.environment.build
        settingsStore = PilotSettingsStore(defaults: .standard)
        settings = settingsStore.current
        zonesSettled = services.zoneBackup.settled
        let hub = services.hub
        router = ShellRouter(hub: hub, defaults: .standard, connection: { await hub.connectionState() },
                             log: services.log)
        let log = services.log
        exitInBackground = ExitInBackground(
            record: { [unowned self] in recordSession("exit_in_background", withFix: true) },
            terminate: {
                log.flush()
                kill(getpid(), SIGKILL)
            })
        services.watchdog.onStoppedEpisodeChange = { [weak self] _ in self?.refreshRuntimeStop() }
        refreshRuntimeStop()
    }

    /// `didFinishLaunching`, background relaunches included: launches every feature entry, starts the
    /// engine once Location was answered, checks the watchdog, flushes the outbox and, when due, refreshes
    /// the hub bearer.
    func launch(reason: LaunchReason) {
        FeatureHost.launchAll(environment)
        if permissions.locationAnswer() != .notAsked { services.engine.start(launch: reason) }
        // A fresh install starts recording once its zones are settled (DEC-062).
        services.zoneBackup.onSettled { [weak self] in Task { @MainActor in self?.zonesDidSettle() } }
        let watchdog = services.watchdog, location = environment.location, outbox = services.outbox
        Task { await watchdog.appDidLaunch(authorization: location.authorization()) }
        // Each unlock re-checks Location: an app that lost Always gets no location wake (R1-ALERTS).
        unlockObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { ShellLauncher.shared.model?.checkLocationAccess(trigger: "unlock") }
        }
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
                // A flush that changed something in a live process also retries a due bearer refresh.
                Task { await self.rotateBearerIfDue() }
            }
        }
    }

    /// Starts recording after onboarding's Location step; does nothing before Location was answered.
    func startTrackingIfAllowed() {
        guard permissions.locationAnswer() != .notAsked else { return }
        services.engine.start(launch: .user)
    }

    /// A significant-change or visit event no subscription heard: the engine acts for the epoch it observed.
    func reviveTracking(_ event: UnheardLocationEvent) {
        checkLocationAccess(trigger: "location_event")
        guard permissions.locationAnswer() != .notAsked else { return }
        services.engine.recover(unheard: event)
    }

    /// The app came to the front: recovers a recording that ended or stayed silent (never after a stop),
    /// checks location access, retries the upload queue, then refreshes the pairing and the hub bearer.
    func sceneBecameActive() {
        exitInBackground.appDidBecomeActive()
        let engine = services.engine
        if permissions.locationAnswer() == .notAsked { engine.recordWake(.foreground) } else { engine.recover(.foreground) }
        checkLocationAccess(trigger: "foreground")
        let outbox = services.outbox
        Task { await outbox.flush(trigger: .relaunch) }
        Task {
            await refreshNotificationAnswer()
            await router.refresh()
            await rotateBearerIfDue()
        }
    }

    func sceneEnteredBackground() { exitInBackground.appDidEnterBackground() }

    /// Location access changed (`authorization`), or the app woke for anything else (nil: read it now);
    /// `trigger` names the wake in the log. One alert per episode; skipped until onboarding is finished.
    func checkLocationAccess(_ authorization: LocationAuthorization? = nil, trigger: String = "onboarding") {
        guard router.onboardingFinished else { return }
        let watchdog = services.watchdog
        let current = authorization ?? environment.location.authorization()
        Task { await watchdog.checkLocationAccess(current, trigger: trigger) }
    }

    /// `checkLocationAccess`, returning once the check has finished (a wake that must not end first).
    func checkLocationAccessNow(trigger: String) async {
        guard router.onboardingFinished else { return }
        await services.watchdog.checkLocationAccess(environment.location.authorization(), trigger: trigger)
    }

    /// A watchdog notification tap: re-arms tracking or opens the Location settings.
    func handleNotificationTap(reason raw: String?) async {
        guard let raw, let reason = WatchdogReason(rawValue: raw) else { return }
        settingsFocusPending = true  // Settings at the tracking card; a persisting stop shows its cause there
        switch await services.watchdog.handleTap(reason) {
        // Restarts even a silent stream or a zone sleep (it reopens or wakes); only once Location was answered.
        case .rearmTracking: if permissions.locationAnswer() != .notAsked { services.engine.restart(.tap) }
        case .openLocationSettings: PermissionRequester.openSystemSettings()
        }
        refreshRuntimeStop()
    }

    /// `handleEventsForBackgroundURLSession`. Calls `completion` itself when the identifier is not the
    /// uploader's. Events that arrive during a launch wait for the launch's first flush, which hands them
    /// over before it opens the upload session, so the system's completion is installed first.
    func handleBackgroundSession(identifier: String, completion: @escaping @Sendable () -> Void) {
        checkLocationAccess(trigger: "upload_session")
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
        await rotateBearerIfDue()
    }

    // MARK: Onboarding and pairing

    func isPaired() async -> Bool {
        await router.refresh()
        return router.isPaired
    }

    /// "Send again": the held back point batches go back to the outbox once and are flushed; one the
    /// hub refuses again is held back again. Held back deletions stay held.
    func sendHeldBackAgain() async {
        _ = try? await services.outbox.sendQuarantinedAgain()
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
            let source: String = if case .rePairRequired? = router.connection { "re_pair_required" } else { "settings" }
            try await services.hub.forgetPairing(source: source)
        } catch {
            return "The pairing could not be removed from this iPhone. Try again."
        }
        BearerRotation(defaults: .standard).forget()
        router.clearCertificateChanged()
        await router.refresh()
        return nil
    }

    func finishOnboarding() { router.finishOnboarding() }

    static func message(for error: any Error) -> String {
        PairingMessage.text(for: error)
    }

    // MARK: Diagnostics

    func update(_ change: (inout PilotSettings) -> Void) {
        let before = settings.contextSettings
        settings = settingsStore.update(change)
        if settings.contextSettings != before { WatchFeature.settingsChanged() }
    }

    func armExitInBackground() {
        exitInBackground.arm()
        exitArmed = true
    }

    func disarmExitInBackground() {
        exitInBackground.disarm()
        exitArmed = false
    }

    /// The phone's log, then every log file received from the watch, for the share sheet.
    func exportLogs() async throws -> (urls: [URL], watchIncomplete: Bool) {
        let watchLogs = AppServices.watchLogDirectory()
        return try await PilotLogExport.collect(
            request: { try await WatchFeature.requestLogs() },
            phone: { try services.log.exportFile() }, watchDirectory: watchLogs)
    }

    func recordSession(_ event: String, withFix: Bool, waited: String? = nil) {
        var fields: [String: DiagnosticsValue] = ["event": .string(event)]
        if let waited { fields["waited"] = .string(waited) }
        if withFix, let fix = lastFix {
            fields["lat"] = .double(fix.latitude)
            fields["lon"] = .double(fix.longitude)
        }
        services.log.record(DiagnosticsEvent(kind: .session, fields: fields))
    }
}
