#if os(iOS)
import Foundation
import UserNotifications

/// The iOS `WatchdogNotificationCentre` over `UNUserNotificationCenter`.
/// - `.immediate` has no trigger.
/// - `userInfo["reason"]` holds `WatchdogReason.rawValue`, so the app's tap handler can call `handleTap`; without a
///   reason it is absent and a tap only opens the app.
/// - Scheduling an identifier that is pending replaces it (the request identifier is the key).
public struct UserNotificationsWatchdogCentre: WatchdogNotificationCentre {
    /// The `userInfo` key holding the `WatchdogReason` raw value.
    public static let reasonKey = "reason"

    nonisolated(unsafe) private let center: UNUserNotificationCenter

    public init(center: UNUserNotificationCenter = .current()) { self.center = center }

    public func schedule(_ notification: WatchdogNotification) async {
        _ = await scheduleReporting(notification)
    }

    public func scheduleReporting(_ notification: WatchdogNotification) async -> WatchdogScheduleResult {
        await scheduleReporting(notification, stillWanted: { true })
    }

    /// `stillWanted` is asked after the (possibly slow) settings read, right before the add.
    public func scheduleReporting(
        _ notification: WatchdogNotification, stillWanted: @escaping @Sendable () async -> Bool
    ) async -> WatchdogScheduleResult {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .denied: return .notAuthorised("denied")
        case .notDetermined: return .notAuthorised("not_determined")
        default: break
        }
        guard await stillWanted() else { return .withdrawn }
        do {
            try await center.add(Self.request(for: notification))
        } catch {
            let error = error as NSError
            return .failed("\(error.domain) \(error.code)")
        }
        return .scheduled(alertSetting: settings.alertSetting == .enabled ? "enabled" : "disabled")
    }

    public func notificationRefusal() async -> String? {
        switch await center.notificationSettings().authorizationStatus {
        case .denied: "denied"
        case .notDetermined: "not_determined"
        default: nil
        }
    }

    public func isDelivered(_ identifier: String) async -> Bool? {
        await center.deliveredNotifications().contains { $0.request.identifier == identifier }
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
        if let reason = notification.reason { content.userInfo = [reasonKey: reason.rawValue] }
        return UNNotificationRequest(identifier: notification.identifier, content: content, trigger: trigger(for: notification.trigger))
    }

    static func trigger(for trigger: WatchdogTrigger) -> UNNotificationTrigger? {
        switch trigger {
        case .immediate:
            return nil
        case .after(let seconds):
            return UNTimeIntervalNotificationTrigger(timeInterval: max(1, seconds), repeats: false)
        }
    }
}
#endif
