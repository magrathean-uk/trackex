import Foundation
import WatchKit

/// Launch and background tasks for the tracker. Every launch, foreground or background, starts it, so the
/// first run after a watch restart detects the restart without the app being opened.
final class TrackexWatchDelegate: NSObject, WKApplicationDelegate {
    /// Runs on the main thread before the launch finishes, so the notification delegate is installed before a
    /// launching tap on the re-arm or dead-man notification is delivered.
    func applicationDidFinishLaunching() {
        MainActor.assumeIsolated {
            WatchTracker.shared.start()
            WatchStatusModel.shared.refresh()
            WatchStatusModel.shared.observe()
        }
    }

    func applicationDidBecomeActive() {
        Task { @MainActor in WatchTracker.shared.becameActive() }
    }

    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        for task in backgroundTasks {
            switch task {
            case let refresh as WKApplicationRefreshBackgroundTask:
                Task { @MainActor in
                    WatchTracker.shared.start()
                    WatchTracker.shared.tick()
                    WatchTracker.shared.scheduleRefresh()
                    refresh.setTaskCompletedWithSnapshot(false)
                }
            case let connectivity as WKWatchConnectivityRefreshBackgroundTask:
                Task { @MainActor in WatchTracker.shared.handleConnectivity(connectivity) }
            case let snapshot as WKSnapshotRefreshBackgroundTask:
                snapshot.setTaskCompleted(restoredDefaultState: true, estimatedSnapshotExpiration: .distantFuture, userInfo: nil)
            default:
                task.setTaskCompletedWithSnapshot(false)
            }
        }
    }
}

/// The complication's link (`trackex://press`).
enum WatchLinkTarget {
    static let scheme = "trackex"

    static func isPress(_ url: URL) -> Bool { url.scheme == scheme && url.host() == "press" }
}
