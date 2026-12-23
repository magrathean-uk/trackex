import CoreMotion
import Foundation

/// Activity updates are advisory; dormant location fixes also detect movement. Core Motion reports changes
/// only, so the time of the latest confident moving update is kept in `lastMovingAt`, and the tracker counts
/// it again on a tick while the policy allows (`WatchTrackingPolicy.countsActivity`). Any other update
/// (unknown, low confidence or stationary) clears it, and so does GPS showing no movement (`clearMoving`).
@MainActor
final class WatchMotionMonitor {
    private let manager = CMMotionActivityManager()
    var onMoving: (() -> Void)?
    /// A confident stationary activity.
    var onStill: (() -> Void)?
    /// When the latest update was a confident walking, running, cycling or vehicle activity; nil otherwise.
    private(set) var lastMovingAt: Date?
    private var started = false

    func start() {
        guard !started, CMMotionActivityManager.isActivityAvailable() else { return }
        started = true
        manager.startActivityUpdates(to: .main) { [weak self] activity in
            guard let activity else { return }
            let confident = activity.confidence != .low
            let moving = confident && (activity.walking || activity.running || activity.cycling || activity.automotive)
            let still = confident && activity.stationary && !moving
            MainActor.assumeIsolated {
                guard let self else { return }
                if moving {
                    self.lastMovingAt = Date()
                    self.onMoving?()
                } else {
                    self.lastMovingAt = nil
                    if still { self.onStill?() }
                }
            }
        }
    }

    /// GPS refuted the activity report: only a new Core Motion update can count as movement again.
    func clearMoving() {
        lastMovingAt = nil
    }

    func stop() {
        started = false
        manager.stopActivityUpdates()
        clearMoving()
    }
}
