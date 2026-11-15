import CoreMotion
import Foundation

/// Activity updates are advisory; dormant location fixes also detect movement.
@MainActor
final class WatchMotionMonitor {
    private let manager = CMMotionActivityManager()
    var onMoving: (() -> Void)?
    private var started = false

    func start() {
        guard !started, CMMotionActivityManager.isActivityAvailable() else { return }
        started = true
        manager.startActivityUpdates(to: .main) { [weak self] activity in
            guard let activity, activity.confidence != .low,
                  activity.walking || activity.running || activity.cycling || activity.automotive else { return }
            MainActor.assumeIsolated { self?.onMoving?() }
        }
    }
}
