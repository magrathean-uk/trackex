import Foundation
import TrackexCore

/// Keeping the leave circle around the phone.
extension PhoneWatchdog {
    /// Moves the circle after an exit, whatever the exit led to. The phone has left it, and Core Location reports an
    /// exit only when a region is left: a circle the phone is outside of never reports again, so a restart that
    /// brings no point would never be retried. Without a recent position the circle follows once one fix arrives.
    func followExit(_ event: WatchdogRegionExit, now: Date) {
        if let coordinate = event.freshCoordinate(now: now) ?? recentCoordinate(now: now) {
            recenter(coordinate)
            return
        }
        regionMonitor?.requestFix { [weak self] fix in self?.requestedFixArrived(fix) }
    }

    /// The last stored point's place, while it still says where the phone is.
    private func recentCoordinate(now: Date) -> Coordinate? {
        guard let lastPoint, abs(now.timeIntervalSince(lastPoint.timestamp)) <= Self.freshSeconds else { return nil }
        return lastPoint.coordinate
    }

    /// A stored point newer than the fix has already moved the circle.
    private func requestedFixArrived(_ fix: WatchdogFix) {
        guard !retired, abs(clock().timeIntervalSince(fix.timestamp)) <= Self.freshSeconds,
              lastPoint.map({ fix.timestamp > $0.timestamp }) ?? true else { return }
        recenter(fix.coordinate)
    }

    func recenter(_ coordinate: Coordinate) {
        let circle = ZoneCircle(centre: coordinate, radiusMetres: currentRadius())
        armedCircle = circle
        regionMonitor?.monitor(circle)
    }
}
