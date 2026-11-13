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
        AppModel.shared.launch(reason: reason)
        return true
    }

    func application(
        _ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        nonisolated(unsafe) let completion = completionHandler
        Task {
            let handled = await AppModel.shared.handleBackgroundSession(identifier: identifier) {
                Task { @MainActor in completion() }
            }
            if !handled { completion() }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let reason = response.notification.request.content.userInfo[UserNotificationsWatchdogCentre.reasonKey] as? String
        await AppModel.shared.handleNotificationTap(reason: reason)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
