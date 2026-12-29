import Observation
import TrackexCore
import TrackexHubClient
import TrackexStore
import TrackexTracking
import TrackexWatchSync
import UIKit
import UserNotifications

/// Starts the shell from `didFinishLaunching` on every launch, background relaunches included, as the
/// engine requires; the launch reason comes from the launch options. Routes watchdog notification taps
/// and the upload session's background events.
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        TrackexTelemetry.start()
        let reason = LaunchReason(launchOptions: launchOptions, applicationState: application.applicationState)
        ShellLauncher.shared.start(reason: reason)
        return true
    }

    /// Hands the events to the model at once when it exists, so a launch's first flush installs the system's
    /// completion before it opens the upload session. Otherwise waits for the build. The system's completion
    /// handler is called at the latest `sessionEventsWait` after this call, however long the build, a
    /// settlement or the flush after it takes; unsettled batches stay pending for the next wake.
    func application(
        _ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        nonisolated(unsafe) let completion = completionHandler
        let bounded = BoundedCompletion(
            limit: ShellLauncher.sessionEventsWait, handler: { Task { @MainActor in completion() } })
        let deliver: @Sendable () -> Void = { bounded.call() }
        let launcher = ShellLauncher.shared
        if launcher.reset != nil { bounded.call(); return }
        if let model = launcher.modelIfBuildable() {
            model.handleBackgroundSession(identifier: identifier, completion: deliver)
            return
        }
        Task {
            guard let model = await launcher.ready(within: ShellLauncher.sessionEventsWait) else {
                bounded.call()
                return
            }
            model.handleBackgroundSession(identifier: identifier, completion: deliver)
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let reason = response.notification.request.content.userInfo[UserNotificationsWatchdogCentre.reasonKey] as? String
        // The callback updates UIKit's restoration state. Build 18's async bridge returned it off the main actor.
        nonisolated(unsafe) let completeOnMain = completionHandler
        Task { @MainActor in
            defer { completeOnMain() }
            guard let model = await ShellLauncher.shared.ready() else { return }
            model.services.log.record(DiagnosticsEvent(kind: .alert, fields: [
                "watchdog": .string("notification_tapped"), "reason": .string(reason ?? "unknown")
            ]))
            await model.handleNotificationTap(reason: reason)
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let reason = notification.request.content.userInfo[UserNotificationsWatchdogCentre.reasonKey] as? String
        let identifier = notification.request.identifier
        // A Location alert whose cause is already gone (access restored while it was being added) is
        // being taken back: it is not shown in front.
        let present = await MainActor.run { () -> Bool in
            guard let model = ShellLauncher.shared.model else { return true }
            let show = PhoneWatchdog.presentable(identifier, authorization: model.environment.location.authorization())
            model.services.log.record(DiagnosticsEvent(kind: .alert, fields: [
                "watchdog": .string(show ? "notification_presented" : "notification_stale"),
                "reason": .string(reason ?? "unknown")
            ]))
            return show
        }
        if identifier == WatchdogIdentifiers.silentAlert, let model = await ShellLauncher.shared.model {
            // "Tracking is off" fired while in front: Settings shows Stopped with Fix and the badge now.
            await model.services.watchdog.silentAlertPresented()
            await model.refreshRuntimeStop()
        }
        return present ? [.banner, .sound] : []
    }
}

/// Builds the shell (`AppModel`) and launches it once.
///
/// Every launch, background relaunches included, starts a build at once and returns: the store opens off the
/// main actor (`openStore`), since migrating a large history after an update can take longer than the launch
/// watchdog allows; the window says "Updating your history" meanwhile (`updatingHistory`), and on a relaunch
/// for a location event `LaunchLocation` holds what Core Location delivers until the engine starts. The rest of
/// the build runs on the main actor once the store is open. Before the first unlock after a restart the store
/// cannot be opened: the open is the first thing the build reads or writes (settings and install id come after),
/// so that attempt throws and leaves nothing behind. `UIApplication.isProtectedDataAvailable` is not consulted:
/// it is false whenever the phone is locked, while the store and the Keychain stay readable after the first
/// unlock, so a locked relaunch builds and tracks as usual. A failed build keeps the launch reason and is tried
/// again at `protectedDataDidBecomeAvailableNotification`, at the next activation and whenever a background
/// event asks for the model. The open is one main-actor state machine (`OpenState`): a build asked for while an
/// open runs (the first unlock arriving as that open fails off the main actor) is remembered and runs as soon as
/// the open fails, so it is never lost.
@MainActor @Observable
final class ShellLauncher {
    enum ResetState {
        case erasing
        case failed([ResetTrackex.Failure])
    }

    /// Where the store open stands. Changed only on the main actor.
    enum OpenState {
        case idle
        /// An open runs off the main actor; `retry` is set when a build was asked for meanwhile.
        case opening(Task<Void, Never>, retry: Bool)
        case open(AppModel)
        /// The last open or assembly failed; the next build tries again.
        case failed(StoreOpenFailure)
    }

    static let shared = ShellLauncher(
        openStore: { migrating in try AppServices.openStore(migrating: migrating) },
        assemble: { store in AppModel.make(store: store) }, openWatch: .live)
    /// How long background session events wait for a build before the system's completion is called.
    static let sessionEventsWait: Duration = .seconds(20)

    private(set) var state: OpenState = .idle
    /// True while the store opening now runs a migration.
    private(set) var updatingHistory = false
    private(set) var reset: ResetState?
    private(set) var watchEraseQueued = false
    @ObservationIgnored private var eraser: ResetTrackex?
    @ObservationIgnored private let marker: ResetMarker
    @ObservationIgnored private let makeReset: @MainActor (AppModel?, ResetMarker, WatchErase) -> ResetTrackex
    @ObservationIgnored private var resetTime: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private let openStore: @Sendable (_ migrating: () -> Void) throws -> PhoneStore
    @ObservationIgnored private let assemble: @MainActor (PhoneStore) throws -> AppModel
    /// What a failed open leaves behind: its error, and an alert when it happened in the background.
    @ObservationIgnored let openWatch: StoreOpenWatch
    @ObservationIgnored private var setup = DueSetup()
    @ObservationIgnored private var openings = 0
    /// Background time asked for while the store opens, so a background launch is not suspended mid-migration.
    @ObservationIgnored private var openTime: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var reason: LaunchReason = .user
    @ObservationIgnored private var launchRequested = false
    @ObservationIgnored private var launched = false
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var waiters: [UUID: CheckedContinuation<AppModel?, Never>] = [:]

    var model: AppModel? {
        if case .open(let model) = state { model } else { nil }
    }

    /// Why the last build attempt failed; nil while none has.
    var openFailure: StoreOpenFailure? {
        if case .failed(let failure) = state { failure } else { nil }
    }

    /// The store open in flight, off the main actor.
    var opening: Task<Void, Never>? {
        if case .opening(let task, _) = state { task } else { nil }
    }

    /// `openStore` runs off the main actor and calls its argument before a migration; `assemble` builds the
    /// model over the opened store on the main actor. Tests pass their own.
    init(
        openStore: @escaping @Sendable (_ migrating: () -> Void) throws -> PhoneStore,
        assemble: @escaping @MainActor (PhoneStore) throws -> AppModel,
        marker: ResetMarker = .live, openWatch: StoreOpenWatch = StoreOpenWatch(),
        makeReset: @escaping @MainActor (AppModel?, ResetMarker, WatchErase) -> ResetTrackex = {
            ResetTrackex.live(model: $0, marker: $1, request: $2)
        }
    ) {
        self.openStore = openStore
        self.assemble = assemble
        self.marker = marker
        self.openWatch = openWatch
        self.makeReset = makeReset
    }

    /// `didFinishLaunching`: prepares the location source, starts the build and returns at once; when the store
    /// cannot be opened yet, tries again later.
    func start(reason: LaunchReason) {
        self.reason = reason
        launchRequested = true
        if resumePendingReset() {
            if eraser == nil { retryLater() }
            return
        }
        LaunchLocation.prepare()
        build()
        if !launched { retryLater() }
    }

    /// The model. Only for callers that run once it exists (the window shows `RootView` only then, and the
    /// feature entries launch from it).
    func requireModel() -> AppModel {
        guard let model else { fatalError("trackex used its model before the store was open") }
        return model
    }

    /// The model if it exists; otherwise starts a build and returns nil.
    func modelIfBuildable() -> AppModel? {
        if model == nil { build() }
        return model
    }

    /// Waits for the model: a background event or a notification tap can arrive before a build succeeded.
    /// Starts a build first. With `limit`, gives up after that long and returns nil.
    func ready(within limit: Duration? = nil) async -> AppModel? {
        guard reset == nil else { return nil }
        if let model = modelIfBuildable() { return model }
        let id = UUID()
        if let limit {
            Task {
                try? await Task.sleep(for: limit)
                self.waiters.removeValue(forKey: id)?.resume(returning: nil)
            }
        }
        return await withCheckedContinuation { waiters[id] = $0 }
    }

    func sceneBecameActive() {
        if case .failed = reset, eraser == nil { retryReset(); return }
        build()
        model?.sceneBecameActive()
        // Not while a reset erases the usage counts: this would write new ones.
        if reset == nil { TrackexTelemetry.sceneBecameActive() }
        setup.sceneBecameActive()
        recordSetupIfDue()
    }

    /// Now, or when the model reports its first read of the pairing (`AppModel.pairingRead`).
    func recordSetupIfDue() {
        guard let model, setup.take(pairingKnown: model.router.connection != nil) else { return }
        model.recordSetup()
    }

    /// The build-failed screen's button.
    func tryAgain() { build() }

    /// From Settings, or without a model from the screen that says the history is damaged.
    func resetTrackex() {
        guard reset == nil, model != nil || openFailure?.isDamaged == true else { return }
        if model == nil { LaunchLocation.discard() }
        beginReset(makeReset(model, marker, WatchErase()))
    }

    func retryReset() {
        guard case .failed = reset else { return }
        if let eraser { beginReset(eraser) } else if !resumePendingReset() { reset = nil; build() }
    }

    func dismissWatchEraseNotice() { watchEraseQueued = false }

    private func resumePendingReset() -> Bool {
        do {
            guard let request = try marker.pending() else { return false }
            beginReset(makeReset(nil, marker, request))
        } catch {
            reset = .failed([ResetTrackex.Failure(step: .saveRequest, code: ResetLog.code(error))])
        }
        return true
    }

    private func beginReset(_ eraser: ResetTrackex) {
        self.eraser = eraser
        reset = .erasing
        state = .idle
        for waiter in waiters.values { waiter.resume(returning: nil) }
        waiters = [:]
        resetTime = UIApplication.shared.beginBackgroundTask(withName: "trackex.reset") { [weak self] in
            MainActor.assumeIsolated { self?.endResetTime() }
        }
        Task {
            defer { endResetTime() }
            let result = await eraser.run()
            guard result.failures.isEmpty else { reset = .failed(result.failures); return }
            self.eraser = nil
            watchEraseQueued = result.watch == .queued && WatchEraseJournal.shared.pending() != nil
            reason = .user
            launched = false
            reset = nil
            build()
        }
    }

    private func endResetTime() {
        guard resetTime != .invalid else { return }
        UIApplication.shared.endBackgroundTask(resetTime)
        resetTime = .invalid
    }

    func refreshWatchEraseNotice() {
        if WatchEraseJournal.shared.pending() == nil { watchEraseQueued = false }
    }

    /// Starts opening the store off the main actor unless the model exists; returns at once. While an open runs
    /// it marks a retry, which starts once that open fails. The model is assembled and launched when the open
    /// finishes (`storeOpened`).
    func build() {
        guard reset == nil else { return }
        switch state {
        case .open:
            finishBuild()
            return
        case .opening(let task, _):
            state = .opening(task, retry: true)
            return
        case .idle, .failed:
            break
        }
        openings += 1
        let attempt = openings, open = openStore
        openTime = UIApplication.shared.beginBackgroundTask(withName: "trackex.store-open") { [weak self] in
            MainActor.assumeIsolated { self?.endOpenTime() }
        }
        let migrating: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in
                guard let self, self.opening != nil, self.openings == attempt else { return }
                self.updatingHistory = true
            }
        }
        let task = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try open(migrating) }
            }.value
            self?.storeOpened(result)
        }
        // The task's result is handled on the main actor, after this turn: the state is set first.
        state = .opening(task, retry: false)
    }

    /// Ends the open's background time. A migration the system then suspends and ends is rolled back and runs
    /// again at the next launch.
    private func endOpenTime() {
        guard openTime != .invalid else { return }
        UIApplication.shared.endBackgroundTask(openTime)
        openTime = .invalid
    }

    private func storeOpened(_ result: Result<PhoneStore, any Error>) {
        guard case .opening(_, let retry) = state else { return }
        updatingHistory = false
        do {
            let built = try assemble(result.get())
            state = .open(built)
            endOpenTime()
            openWatch.opened(log: built.services.log)
            let lastPhonePoint = built.services.lastPhonePoint
            // A presence ping is often the only wake a phone app that lost Always gets during a walk.
            WatchFeature.setPhoneFixProvider {
                await MainActor.run { ShellLauncher.shared.model?.checkLocationAccess(trigger: "presence_ping") }
                return await lastPhonePoint()
            }
        } catch {
            state = .failed(openWatch.failed(error, retries: retry))
            endOpenTime()
            // A build asked for while this open ran (the first unlock, an activation) runs now.
            if retry { build() }
            return
        }
        finishBuild()
    }

    private func finishBuild() {
        guard let model else { return }
        let pending = waiters.values
        waiters = [:]
        for waiter in pending { waiter.resume(returning: model) }
        guard launchRequested, !launched else { return }
        launched = true
        stopRetrying()
        model.launch(reason: reason)
        LaunchLocation.settle(log: model.services.log)
    }

    private func retryLater() {
        guard observers.isEmpty else { return }
        let centre = NotificationCenter.default
        for name in [UIApplication.protectedDataDidBecomeAvailableNotification, UIApplication.didBecomeActiveNotification] {
            observers.append(centre.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if case .failed = self.reset, self.eraser == nil { self.retryReset() } else { self.build() }
                }
            })
        }
    }

    private func stopRetrying() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }
}
