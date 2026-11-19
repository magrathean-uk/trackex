import Foundation
import UserNotifications
import WatchKit

/// Local notifications on the watch: the single re-arm notification under A, the dead-man notification that
/// stands in for it when the app is not running, and the nudge under B. The phone never alerts for the watch.
@MainActor
final class PilotNotifications: NSObject, UNUserNotificationCenterDelegate {
    nonisolated static let reArmIdentifier = "trackex.rearm"
    nonisolated static let nudgeIdentifier = "trackex.nudge"
    /// Pending while A is armed and pushed forward by the running app; it fires only if the app stopped running.
    nonisolated static let deadManIdentifier = "trackex.rearm.check"

    /// The re-arm notification was tapped (the tap opens the app).
    var onReArmTapped: (() -> Void)?

    private var center: UNUserNotificationCenter { UNUserNotificationCenter.current() }

    func install() {
        center.delegate = self
    }

    func requestAuthorization() {
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// The watch's notification permission now. `add` does not fail with alerts off, so this is the only way to
    /// know a posted notification could not be seen.
    func accessNow() async -> NotificationAccess {
        let current = self.center
        let settings = await withCheckedContinuation { (continuation: CheckedContinuation<(String, String), Never>) in
            current.getNotificationSettings { @Sendable settings in
                continuation.resume(returning: (Self.name(settings.authorizationStatus), Self.name(settings.alertSetting)))
            }
        }
        return NotificationAccess(authorization: settings.0, alert: settings.1)
    }

    nonisolated private static func name(_ status: UNAuthorizationStatus) -> String {
        switch status {
        case .authorized: "authorized"
        case .denied: "denied"
        case .notDetermined: "notDetermined"
        case .provisional: "provisional"
        case .ephemeral: "ephemeral"
        @unknown default: "unknown"
        }
    }

    nonisolated private static func name(_ setting: UNNotificationSetting) -> String {
        switch setting {
        case .enabled: "enabled"
        case .disabled: "disabled"
        case .notSupported: "notSupported"
        @unknown default: "unknown"
        }
    }

    /// Posts the re-arm notification. A fixed identifier means a repeat replaces it rather than adding one.
    func postReArm() async -> String? {
        let content = UNMutableNotificationContent()
        content.title = "Trackex needs re-arming"
        content.body = "The watch restarted. Tap to re-arm tracking."
        content.sound = .default
        return await post(Self.reArmIdentifier, content)
    }

    /// Schedules the dead-man notification `seconds` ahead, replacing the pending one. Nil when scheduled,
    /// otherwise the error text.
    func scheduleDeadMan(after seconds: TimeInterval) async -> String? {
        let content = UNMutableNotificationContent()
        content.title = "Trackex needs re-arming"
        content.body = "Watch tracking has stopped. Tap to start it again."
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
        return await post(Self.deadManIdentifier, content, trigger: trigger)
    }

    /// Withdraws the pending dead-man notification; one already shown stays.
    func cancelDeadMan() {
        center.removePendingNotificationRequests(withIdentifiers: [Self.deadManIdentifier])
    }

    /// Whether the dead-man notification fired and is still shown.
    func deadManDelivered() async -> Bool {
        let current = self.center
        return await withCheckedContinuation { continuation in
            // Sendable, so the callback does not inherit the main actor: the centre calls it on its own queue.
            current.getDeliveredNotifications { @Sendable delivered in
                continuation.resume(returning: delivered.contains { $0.request.identifier == Self.deadManIdentifier })
            }
        }
    }

    func removeDeliveredDeadMan() {
        center.removeDeliveredNotifications(withIdentifiers: [Self.deadManIdentifier])
    }

    /// The re-arm episode is over: neither re-arm notification may stay on the watch.
    func removeReArm() {
        let identifiers = [Self.reArmIdentifier, Self.deadManIdentifier]
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        center.removePendingNotificationRequests(withIdentifiers: [Self.reArmIdentifier])
    }

    /// The haptic nudge: played directly, and as a notification when the app is not in the foreground.
    func nudge(appActive: Bool) async -> String? {
        WKInterfaceDevice.current().play(.notification)
        guard !appActive else { return nil }
        let content = UNMutableNotificationContent()
        content.title = "Phone missing?"
        content.body = "Your phone seems to be away. Press the Action button or open Trackex to turn on tracking."
        content.sound = .default
        return await post(Self.nudgeIdentifier, content)
    }

    /// Nil when posted, otherwise the error text.
    private func post(
        _ identifier: String, _ content: UNMutableNotificationContent, trigger: UNNotificationTrigger? = nil
    ) async -> String? {
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        do {
            try await center.add(request)
            return nil
        } catch {
            return "\(error)"
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let identifier = response.notification.request.identifier
        let opened = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        guard identifier == Self.reArmIdentifier || identifier == Self.deadManIdentifier, opened else { return }
        await MainActor.run { self.onReArmTapped?() }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
