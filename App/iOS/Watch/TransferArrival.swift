import Foundation
import TrackexTracking

/// The `app_state` field of a `transfer` line (`tools/pilot/README.md`).
enum ArrivalState: String, Sendable {
    case notRunning = "not_running"
    case background
    case foreground
}

/// Decides whether a watch transfer arrived while the app was not running. iOS starts a terminated app in
/// the background to deliver queued transfers, and WatchConnectivity hands them over right after activation.
/// So a delivery counts as `not_running` when the process was not started by G (`launchReason` is not `.user`),
/// the app has not yet been active, and the delivery comes within `drainSeconds` of the process start.
/// Any other delivery is `foreground` when the app is active and `background` otherwise.
struct ArrivalClassifier: Sendable {
    static let drainSeconds: TimeInterval = 30

    var launchReason: LaunchReason
    var processStart: Date
    var hasBeenActive: Bool

    func classify(now: Date, isActive: Bool) -> ArrivalState {
        if !hasBeenActive, launchReason != .user, now.timeIntervalSince(processStart) <= Self.drainSeconds {
            return .notRunning
        }
        return isActive ? .foreground : .background
    }
}
