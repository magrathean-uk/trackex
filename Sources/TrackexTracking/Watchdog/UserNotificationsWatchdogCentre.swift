#if os(iOS)
import CoreLocation
import Foundation
import UserNotifications

/// The iOS `WatchdogNotificationCentre` over `UNUserNotificationCenter`.
/// - `.leavingCircle` becomes a non-repeating `UNLocationNotificationTrigger` on a `CLCircularRegion`
///   that notifies on exit only; `.immediate` has no trigger.
/// - `userInfo["reason"]` holds `WatchdogReason.rawValue`, so the app's tap handler can call `handleTap`.
/// - Scheduling an identifier that is pending replaces it (the request identifier is the key).
public struct UserNotificationsWatchdogCentre: WatchdogNotificationCentre {
    /// The `userInfo` key holding the `WatchdogReason` raw value.
    public static let reasonKey = "reason"

    nonisolated(unsafe) private let center: UNUserNotificationCenter

    public init(center: UNUserNotificationCenter = .current()) { self.center = center }

    public func schedule(_ notification: WatchdogNotification) async {
        try? await center.add(Self.request(for: notification))
    }

    public func remove(identifiers: [String]) async {
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    static func request(for notification: WatchdogNotification) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.body = notification.body
        content.sound = .default
        content.userInfo = [reasonKey: notification.reason.rawValue]
        return UNNotificationRequest(identifier: notification.identifier, content: content, trigger: trigger(for: notification.trigger))
    }

    static func trigger(for trigger: WatchdogTrigger) -> UNNotificationTrigger? {
        switch trigger {
        case .immediate:
            return nil
        case .leavingCircle(let circle):
            let region = CLCircularRegion(
                center: CLLocationCoordinate2D(latitude: circle.centre.latitude, longitude: circle.centre.longitude),
                radius: circle.radiusMetres, identifier: WatchdogIdentifiers.leaveCircle)
            region.notifyOnEntry = false
            region.notifyOnExit = true
            return UNLocationNotificationTrigger(region: region, repeats: false)
        }
    }
}
#endif
