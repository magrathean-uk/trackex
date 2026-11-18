import Observation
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
        ShellLauncher.shared.start(reason: reason, protectedDataAvailable: application.isProtectedDataAvailable)
        return true
    }

    func application(
        _ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        nonisolated(unsafe) let completion = completionHandler
        Task {
            let model = await ShellLauncher.shared.ready()
            let handled = await model.handleBackgroundSession(identifier: identifier) {
                Task { @MainActor in completion() }
            }
            if !handled { completion() }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let reason = response.notification.request.content.userInfo[UserNotificationsWatchdogCentre.reasonKey] as? String
        let model = await ShellLauncher.shared.ready()
        await model.handleNotificationTap(reason: reason)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}

/// Builds the shell (`AppModel`) once the phone's protected data can be read, and launches it once.
///
/// After a restart the store, the settings and the install id cannot be read until the first unlock. A
/// background relaunch in that window (Core Location, a watch transfer) must not build the services: it
/// would crash on the store or write a new install id. The build and the launch then wait for
/// `protectedDataDidBecomeAvailableNotification`, keeping the original launch reason. A build that fails
/// for another reason is tried again at the next unlock or activation. With protected data readable at
/// launch, the shell is built and launched in `didFinishLaunching` as before.
@MainActor @Observable
final class ShellLauncher {
    static let shared = ShellLauncher()

    private(set) var model: AppModel?
    /// True while the last build attempt failed with protected data readable.
    private(set) var buildFailed = false
    @ObservationIgnored private var reason: LaunchReason = .user
    @ObservationIgnored private var launchRequested = false
    @ObservationIgnored private var launched = false
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var waiters: [CheckedContinuation<AppModel, Never>] = []

    /// `didFinishLaunching`: builds and launches now when protected data is readable, otherwise once it is.
    func start(reason: LaunchReason, protectedDataAvailable: Bool) {
        self.reason = reason
        launchRequested = true
        if protectedDataAvailable { build() }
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

    /// Waits for the model: a background session event or a notification tap can arrive before the build.
    func ready() async -> AppModel {
        if let model { return model }
        return await withCheckedContinuation { waiters.append($0) }
    }

    func sceneBecameActive() {
        build()
        model?.sceneBecameActive()
    }

    private func build() {
        if model == nil {
            guard UIApplication.shared.isProtectedDataAvailable else { return }
            do {
                model = try AppModel.make()
                buildFailed = false
            } catch {
                buildFailed = true
                return
            }
        }
        guard let model else { return }
        let pending = waiters
        waiters = []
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
