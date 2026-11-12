import Foundation
import WatchKit

/// Launch and background tasks. Every launch, foreground or background, starts the pilot, so the first
/// run after a watch restart (woken by a background refresh or a WatchConnectivity delivery) detects the
/// restart without the app being opened.
final class WatchAppDelegate: NSObject, WKApplicationDelegate {
    func applicationDidFinishLaunching() {
        PilotController.shared.start()
    }

    func applicationDidBecomeActive() {
        PilotController.shared.becameActive()
    }

    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        let controller = PilotController.shared
        for task in backgroundTasks {
            switch task {
            case let refresh as WKApplicationRefreshBackgroundTask:
                controller.handleRefresh(refresh)
            case let connectivity as WKWatchConnectivityRefreshBackgroundTask:
                controller.handleConnectivity(connectivity)
            case let snapshot as WKSnapshotRefreshBackgroundTask:
                snapshot.setTaskCompleted(restoredDefaultState: true, estimatedSnapshotExpiration: .distantFuture, userInfo: nil)
            default:
                task.setTaskCompletedWithSnapshot(false)
            }
        }
    }
}

/// The complication's link (`trackex://press?trigger=complication`).
enum PilotLink {
    static let scheme = "trackex"

    static func trigger(of url: URL) -> PilotTrigger? {
        guard url.scheme == scheme, url.host() == "press" else { return nil }
        let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "trigger" }?.value
        return value.flatMap(PilotTrigger.init(rawValue:)) ?? .complication
    }
}
