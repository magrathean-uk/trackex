import SwiftUI

@main
struct TrackexWatchApp: App {
    @WKApplicationDelegateAdaptor(TrackexWatchDelegate.self) private var delegate
    /// The foreground signal: under the SwiftUI life cycle the delegate's `applicationDidBecomeActive` is not
    /// called (build 14: the notification permission was still not determined after days of use).
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            WatchStatusView(model: .shared)
                .environment(\.colorScheme, .dark)
                #if DEBUG
                .task { if ComplicationShots.requested { ComplicationShots.renderAll() } }
                #endif
                .onOpenURL { url in
                    if WatchLinkTarget.isPress(url) { WatchStatusModel.shared.pressFromComplication(url) }
                }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active { WatchTracker.shared.becameActive() }
                }
        }
    }
}
