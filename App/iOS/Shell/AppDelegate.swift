import Observation
import TrackexCore
import TrackexHubClient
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
            guard let model = await ShellLauncher.shared.ready(within: ShellLauncher.sessionEventsWait) else { return }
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
/// Every launch, background relaunches included, tries the build at once. Before the first unlock after a
/// restart the store cannot be opened: `AppServices.make` opens it before it reads or writes anything else
/// (settings, install id), so that attempt throws and leaves nothing behind. `UIApplication.isProtectedDataAvailable`
/// is not consulted: it is false whenever the phone is locked, while the store and the Keychain stay
/// readable after the first unlock, so a locked relaunch builds and tracks as usual. A failed build keeps the
/// launch reason and is tried again at `protectedDataDidBecomeAvailableNotification`, at the next activation
/// and whenever a background event asks for the model.
@MainActor @Observable
final class ShellLauncher {
    static let shared = ShellLauncher()
    /// How long background session events wait for a build before the system's completion is called.
    static let sessionEventsWait: Duration = .seconds(20)

    private(set) var model: AppModel?
    /// True while the last build attempt failed.
    private(set) var buildFailed = false
    @ObservationIgnored private var reason: LaunchReason = .user
    @ObservationIgnored private var launchRequested = false
    @ObservationIgnored private var launched = false
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var waiters: [UUID: CheckedContinuation<AppModel?, Never>] = [:]

    /// `didFinishLaunching`: builds and launches now; when the store cannot be opened yet, tries again later.
    func start(reason: LaunchReason) {
        self.reason = reason
        launchRequested = true
        build()
        if !launched { retryLater() }
    }

    /// The model, built now if it does not exist yet. Only for callers that run on an unlocked phone (the
    /// window, feature entries, closures the model itself installed).
    func requireModel() -> AppModel {
        if let model { return model }
        build()
        guard let model else { fatalError("trackex could not open its store") }
        return model
    }

    /// The model if it exists or can be built now; nil while the store cannot be opened.
    func modelIfBuildable() -> AppModel? {
        if model == nil { build() }
        return model
    }

    /// Waits for the model: a background event or a notification tap can arrive before a build succeeded.
    /// Tries a build first. With `limit`, gives up after that long and returns nil.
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

    private func build() {
        if model == nil {
            do {
                let built = try AppModel.make()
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
        }
        guard let model else { return }
        let pending = waiters.values
        waiters = [:]
        for waiter in pending { waiter.resume(returning: model) }
        guard launchRequested, !launched else { return }
        launched = true
        stopRetrying()
        model.launch(reason: reason)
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
