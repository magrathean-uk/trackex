import TrackexTracking
import UIKit

/// Starts the shell from `didFinishLaunching` on every launch, background relaunches included, as the
/// engine requires; the launch reason comes from the launch options.
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let reason = LaunchReason(launchOptions: launchOptions, applicationState: application.applicationState)
        AppModel.shared.launch(reason: reason)
        return true
    }
}
