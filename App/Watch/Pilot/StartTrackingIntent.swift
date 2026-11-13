import AppIntents
import Foundation

/// Mechanism B's one press: the App Intent behind the App Shortcut that the Action button runs. It opens the
/// app, because a location session can only start in the foreground, and drives `WatchTracker`: under B it
/// starts full tracking, under A it arms tracking, or re-arms it after a restart.
struct StartTrackingIntent: AppIntent {
    static let title: LocalizedStringResource = "Start tracking"
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        WatchTracker.shared.onePress()
        return .result()
    }
}

/// Exposes the intent as an App Shortcut, so it can be chosen for the Action button.
struct TrackexWatchShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartTrackingIntent(),
            phrases: ["Start tracking with \(.applicationName)", "Track with \(.applicationName)"],
            shortTitle: "Start tracking",
            systemImageName: "location.fill")
    }
}
