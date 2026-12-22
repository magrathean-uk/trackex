import Foundation
import UserNotifications
import WatchKit

/// Local notifications on the watch: the single re-arm notification under A, the dead-man notification that
/// stands in for it when the app is not running. The phone never alerts for the watch.
@MainActor
final class PilotNotifications: NSObject, UNUserNotificationCenterDelegate {
    nonisolated static let reArmIdentifier = "trackex.rearm"
    /// Pending during active recording and pushed forward while the recording app runs.
    nonisolated static let deadManIdentifier = "trackex.rearm.check"

    /// The re-arm notification was tapped (the tap opens the app).
    var onReArmTapped: ((String) -> Void)?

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
    func postReArm(episodeID: String) async -> String? {
        let content = UNMutableNotificationContent()
        content.userInfo = ["episodeID": episodeID]
        content.title = "Watch restarted"
        content.body = "Tap to re-arm tracking."
        content.sound = .default
        return await post(Self.reArmIdentifier, content)
    }

    /// Schedules the dead-man notification `seconds` ahead, replacing the pending one. Nil when scheduled,
    /// otherwise the error text.
    func scheduleDeadMan(after seconds: TimeInterval) async -> String? {
        let content = UNMutableNotificationContent()
        content.title = "Check Trackex recording"
        content.body = "Open Trackex to check that Watch recording is still running."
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

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let identifier = response.notification.request.identifier
        let isReArm = identifier == Self.reArmIdentifier
        let episodeID = response.notification.request.content.userInfo["episodeID"] as? String
        let opened = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        // Keep the system's notification-response completion on the UI actor too.
        nonisolated(unsafe) let completeOnMain = completionHandler
        Task { @MainActor in
            defer { completeOnMain() }
            if isReArm && opened, let episodeID { onReArmTapped?(episodeID) }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
