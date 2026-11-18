import CoreMotion
import Foundation

/// Activity updates are advisory; dormant location fixes also detect movement. Core Motion reports changes
/// only, so the latest confident activity is kept in `isMoving` and the tracker counts it again on each tick
/// while a walk lasts.
@MainActor
final class WatchMotionMonitor {
    private let manager = CMMotionActivityManager()
    var onMoving: (() -> Void)?
    /// A confident stationary activity.
    var onStill: (() -> Void)?
    /// The latest confident activity is walking, running, cycling or in a vehicle.
    private(set) var isMoving = false
    private var started = false

    func start() {
        guard !started, CMMotionActivityManager.isActivityAvailable() else { return }
        started = true
        manager.startActivityUpdates(to: .main) { [weak self] activity in
            guard let activity, activity.confidence != .low else { return }
            let moving = activity.walking || activity.running || activity.cycling || activity.automotive
            let still = activity.stationary && !moving
            guard moving || still else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isMoving = moving
                if moving { self.onMoving?() } else { self.onStill?() }
            }
        }
    }
}
