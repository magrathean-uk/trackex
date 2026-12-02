import Observation
import TrackexCore
import TrackexHubClient
import TrackexStore
import TrackexTracking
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
/// event asks for the model.
@MainActor @Observable
final class ShellLauncher {
    static let shared = ShellLauncher(
        openStore: { migrating in try AppServices.openStore(migrating: migrating) },
        assemble: { store in AppModel.make(store: store) })
    /// How long background session events wait for a build before the system's completion is called.
    static let sessionEventsWait: Duration = .seconds(20)

    private(set) var model: AppModel?
    /// True while the last build attempt failed.
    private(set) var buildFailed = false
    /// True while the store opening now runs a migration.
    private(set) var updatingHistory = false
    @ObservationIgnored private let openStore: @Sendable (_ migrating: () -> Void) throws -> PhoneStore
    @ObservationIgnored private let assemble: @MainActor (PhoneStore) throws -> AppModel
    /// The store open in flight, off the main actor.
    @ObservationIgnored private(set) var opening: Task<Void, Never>?
    @ObservationIgnored private var openings = 0
    /// Background time asked for while the store opens, so a background launch is not suspended mid-migration.
    @ObservationIgnored private var openTime: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var reason: LaunchReason = .user
    @ObservationIgnored private var launchRequested = false
    @ObservationIgnored private var launched = false
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var waiters: [UUID: CheckedContinuation<AppModel?, Never>] = [:]

    /// `openStore` runs off the main actor and calls its argument before a migration; `assemble` builds the
    /// model over the opened store on the main actor. Tests pass their own.
    init(
        openStore: @escaping @Sendable (_ migrating: () -> Void) throws -> PhoneStore,
        assemble: @escaping @MainActor (PhoneStore) throws -> AppModel
    ) {
        self.openStore = openStore
        self.assemble = assemble
    }

    /// `didFinishLaunching`: prepares the location source, starts the build and returns at once; when the store
    /// cannot be opened yet, tries again later.
    func start(reason: LaunchReason) {
        self.reason = reason
        launchRequested = true
        LaunchLocation.prepare(reason: reason)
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
        build()
        model?.sceneBecameActive()
    }

    /// The build-failed screen's button.
    func tryAgain() { build() }

    /// Starts opening the store off the main actor unless the model exists or an open is running; returns at
    /// once. The model is assembled and launched when the open finishes (`storeOpened`).
    func build() {
        guard model == nil else {
            finishBuild()
            return
        }
        guard opening == nil else { return }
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
        opening = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try open(migrating) }
            }.value
            self?.storeOpened(result)
        }
    }

    /// Ends the open's background time. A migration the system then suspends and ends is rolled back and runs
    /// again at the next launch.
    private func endOpenTime() {
        guard openTime != .invalid else { return }
        UIApplication.shared.endBackgroundTask(openTime)
        openTime = .invalid
    }

    private func storeOpened(_ result: Result<PhoneStore, any Error>) {
        opening = nil
        updatingHistory = false
        defer { endOpenTime() }
        do {
            let built = try assemble(result.get())
            model = built
            buildFailed = false
            let lastPhonePoint = built.services.lastPhonePoint
            // A presence ping is often the only wake a phone app that lost Always gets during a walk.
            WatchFeature.setPhoneFixProvider {
                await MainActor.run { ShellLauncher.shared.model?.checkLocationAccess(trigger: "presence_ping") }
                return await lastPhonePoint()
            }
        } catch {
            buildFailed = true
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
            observers.append(centre.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { ShellLauncher.shared.build() }
            })
        }
    }

    private func stopRetrying() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }
}
