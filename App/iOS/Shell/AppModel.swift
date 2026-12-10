import Foundation
import Observation
import TrackexCore
import TrackexDiagnostics
import TrackexHubClient
import TrackexStore
import TrackexTracking
import UIKit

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
    /// Points are waiting and every send has failed as unreachable for `HubReachNotice.delay` or more.
    private(set) var hubUnreachable = false
    private(set) var notificationAnswer: PermissionAnswer?
    private(set) var lastFix: Coordinate?
    private(set) var exitArmed = false
    /// False only on a fresh install waiting for its zones (DEC-062): tracking, watch zones and imports wait.
    var zonesSettled: Bool
    /// A confirmed runtime stop (open stopped episode, no zone sleep): badge and "Recording is paused".
    var runtimeStopped = false
    /// A stop notification tap: the tabs show Settings at the tracking card, ahead of restored navigation.
    var settingsFocusPending = false
    /// A Settings page another tab asked for (Days: Settings > Hub when pairing is needed).
    var settingsPagePending: SettingsPage?
    /// The engine's healthy zone sleep, followed through its activity; the tracking card reads it.
    var zoneSleeping = false
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    /// Looks at the hub's reach again when the notice would first show, if nothing changes before.
    @ObservationIgnored private var reachCheck: Task<Void, Never>?
    @ObservationIgnored private var unlockObserver: (any NSObjectProtocol)?
    /// The bearer refresh in flight; pairing and removing the pairing wait for it.
    @ObservationIgnored var rotation: Task<Void, Never>?
    @ObservationIgnored var changingPairing = false
    @ObservationIgnored private(set) var resetting = false
    /// True from `launch` until its first flush starts; session events arriving then wait for that flush.
    @ObservationIgnored private var firstFlushPending = false
    @ObservationIgnored private var pendingSessionEvents: [SessionEvents] = []

    private struct SessionEvents {
        let identifier: String
        let completion: @Sendable () -> Void
    }

    var environment: AppEnvironment { services.environment }

    /// Builds the services over the store `ShellLauncher` opened off the main actor, with the launch's location
    /// source and early capture (`LaunchLocation`).
    static func make(store: PhoneStore) -> AppModel {
        let (location, capture) = LaunchLocation.take()
        let services = AppServices.make(
            store: store, location: location, capture: capture,
            lastFix: { fix in await MainActor.run { ShellLauncher.shared.model?.lastFix = fix } })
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
        // Leaving sample data ("Connect your own hub") reopens onboarding at Hub setup; nothing else starts.
        services.demo.returnToHubSetup = { [weak self] in self?.router.reopenOnboarding(at: .hubSetup) }
        services.watchdog.onStoppedEpisodeChange = { [weak self] _ in self?.refreshRuntimeStop() }
        // The engine's state, not only stored points: a zone sleep starting (or ending) updates the card and
        // the badge at once. The watchdog keeps its own handler first.
        let engineActivity = services.engine.onActivity
        services.engine.onActivity = { [weak self] activity in
            engineActivity?(activity)
            self?.refreshRuntimeStop()
        }
        refreshRuntimeStop()
    }

    /// `didFinishLaunching`, background relaunches included: launches every feature entry, starts the
    /// engine once Location was answered, checks the watchdog, flushes the outbox and, when due, refreshes
    /// the hub bearer.
    func launch(reason: LaunchReason) {
        FeatureHost.launchAll(environment)
        if !router.recordingHeld, permissions.locationAnswer() != .notAsked { services.engine.start(launch: reason) }
        // A fresh install starts recording once its zones are settled (DEC-062).
        services.zoneBackup.onSettled { [weak self] in Task { @MainActor in self?.zonesDidSettle() } }
        let watchdog = services.watchdog, location = environment.location, outbox = services.outbox
        if !router.recordingHeld { Task { await watchdog.appDidLaunch(authorization: location.authorization()) } }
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
                await self.refreshHubReach()
                // A flush that changed something in a live process also retries a due bearer refresh.
                Task { await self.rotateBearerIfDue() }
            }
        }
    }

    /// Starts recording after onboarding's Location step; does nothing before Location was answered.
    func startTrackingIfAllowed() {
        guard !resetting, !router.recordingHeld, permissions.locationAnswer() != .notAsked else { return }
        services.engine.start(launch: .user)
    }

    /// The app came to the front: recovers a recording that ended or stayed silent (never after a stop),
    /// checks location access, retries the upload queue, then refreshes the pairing and the hub bearer.
    func sceneBecameActive() {
        exitInBackground.appDidBecomeActive()
        let engine = services.engine
        if router.recordingHeld || permissions.locationAnswer() == .notAsked {
            engine.recordWake(.foreground)
        } else {
            engine.recover(.foreground)
        }
        checkLocationAccess(trigger: "foreground")
        Task { await resumeUploads() }
        Task {
            await refreshNotificationAnswer()
            await router.refresh()
            await rotateBearerIfDue()
        }
    }

    func sceneEnteredBackground() { exitInBackground.appDidEnterBackground() }

    /// Sets `hubUnreachable` from the outbox, and when it is not shown yet but a failure is running, looks
    /// again when it would be. A success ticks the status stream, which clears it.
    func refreshHubReach() async {
        let since = await services.outbox.hubUnreachableSince()
        let pending = outboxStatus?.pendingPoints ?? 0
        hubUnreachable = HubReachNotice.shows(unreachableSince: since, pendingPoints: pending, now: Date())
        reachCheck?.cancel()
        reachCheck = nil
        guard !hubUnreachable, pending > 0, let due = HubReachNotice.showsAt(unreachableSince: since) else { return }
        reachCheck = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, due.timeIntervalSinceNow) + 1)) } catch { return }
            await self?.refreshHubReach()
        }
    }

    /// Location access changed (`authorization`), or the app woke for anything else (nil: read it now);
    /// `trigger` names the wake in the log. One alert per episode; skipped until onboarding is finished.
    func checkLocationAccess(_ authorization: LocationAuthorization? = nil, trigger: String = "onboarding") {
        guard !resetting, router.onboardingFinished else { return }
        let watchdog = services.watchdog
        let current = authorization ?? environment.location.authorization()
        Task { await watchdog.checkLocationAccess(current, trigger: trigger) }
    }

    /// `checkLocationAccess`, returning once the check has finished (a wake that must not end first).
    func checkLocationAccessNow(trigger: String) async {
        guard !resetting, router.onboardingFinished else { return }
        await services.watchdog.checkLocationAccess(environment.location.authorization(), trigger: trigger)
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
        await resumeUploads()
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
        await pairFailure(invitation).map(Self.message(for:))
    }

    /// `pair(_:)` with the error itself (nil on success), for a page that words some failures on its own.
    func pairFailure(_ invitation: HubInvitation) async -> (any Error)? {
        changingPairing = true
        defer { changingPairing = false }
        await rotation?.value
        do {
            _ = try await services.hub.pair(invitation, deviceName: UIDevice.current.name)
        } catch {
            return error
        }
        await didPair()
        return nil
    }

    /// "Retry save" after `HubPairingNotSaved`: stores the pairing the hub already granted, whatever the
    /// invitation's expiry, since the grant no longer needs it. Nil on success, else the error.
    func retryPairingSave() async -> (any Error)? {
        changingPairing = true
        defer { changingPairing = false }
        await rotation?.value
        do {
            _ = try await services.hub.retryUnsavedPairing()
        } catch {
            return error
        }
        await didPair()
        return nil
    }

    private func didPair() async {
        guard !resetting else { return }
        BearerRotation(defaults: .standard).notePaired(at: Date())
        router.clearCertificateChanged()
        await router.refresh()
        guard !resetting else { return }
        Task { await resumeUploads() }
        ImportFeature.hubPaired(environment)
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

extension AppModel {
    /// Settings' Fix on "Location is not set up": shows the Location prompts, then starts recording if they
    /// allowed it. A refusal leaves the cause as "Location is off", whose Fix opens the system settings.
    func requestLocationAndStart() async {
        _ = await permissions.requestLocation()
        startTrackingIfAllowed()
    }

    /// A significant-change or visit event no subscription heard: the engine acts for the epoch it observed.
    func reviveTracking(_ event: UnheardLocationEvent) {
        checkLocationAccess(trigger: "location_event")
        guard !resetting, !router.recordingHeld, permissions.locationAnswer() != .notAsked else { return }
        services.engine.recover(unheard: event)
    }

    func stopTrackingForReset() {
        resetting = true
        disarmExitInBackground()
        statusTask?.cancel()
        reachCheck?.cancel()
        rotation?.cancel()
        if let unlockObserver { NotificationCenter.default.removeObserver(unlockObserver) }
        unlockObserver = nil
        for events in pendingSessionEvents { events.completion() }
        pendingSessionEvents = []
        firstFlushPending = false
        services.engine.stop()
        services.regionMonitor.stop()
    }

    private func resumeUploads() async {
        if !resetting, case .paired = await services.hub.pairingState(), !resetting {
            _ = try? await services.hub.historyStatus()
        }
        await services.outbox.flush(trigger: .relaunch)
    }
}
