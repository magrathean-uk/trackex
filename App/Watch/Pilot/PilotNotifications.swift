import Foundation
import UserNotifications
import WatchKit

/// Local notifications on the watch: the single re-arm notification under A and the nudge under B. The
/// phone never alerts for the watch.
@MainActor
final class PilotNotifications: NSObject, UNUserNotificationCenterDelegate {
    nonisolated static let reArmIdentifier = "trackex.rearm"
    nonisolated static let nudgeIdentifier = "trackex.nudge"

    /// The re-arm notification was tapped (the tap opens the app).
    var onReArmTapped: (() -> Void)?

    private var center: UNUserNotificationCenter { UNUserNotificationCenter.current() }

    func install() {
        center.delegate = self
    }

    func requestAuthorization() {
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// Posts the re-arm notification. A fixed identifier means a repeat replaces it rather than adding one.
    func postReArm() async -> String? {
        let content = UNMutableNotificationContent()
        content.title = "Trackex needs re-arming"
        content.body = "The watch restarted. Tap to re-arm tracking."
        content.sound = .default
        return await post(Self.reArmIdentifier, content)
    }

    /// The haptic nudge: played directly, and as a notification when the app is not in the foreground.
    func nudge(appActive: Bool) async -> String? {
        WKInterfaceDevice.current().play(.notification)
        guard !appActive else { return nil }
        let content = UNMutableNotificationContent()
        content.title = "Phone missing?"
        content.body = "Your phone seems to be away. Press to start tracking."
        content.sound = .default
        return await post(Self.nudgeIdentifier, content)
    }

    /// Nil when posted, otherwise the error text.
    private func post(_ identifier: String, _ content: UNMutableNotificationContent) async -> String? {
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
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
        guard identifier == Self.reArmIdentifier, opened else { return }
        await MainActor.run { self.onReArmTapped?() }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
