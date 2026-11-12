import SwiftUI

@main
struct TrackexWatchApp: App {
    @WKApplicationDelegateAdaptor(WatchAppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup {
            PilotStatusView(controller: PilotController.shared)
                .onOpenURL { url in
                    if let trigger = PilotLink.trigger(of: url) { PilotController.shared.onePress(trigger) }
                }
        }
    }
}
