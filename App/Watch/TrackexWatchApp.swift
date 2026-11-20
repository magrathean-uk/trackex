import SwiftUI

@main
struct TrackexWatchApp: App {
    @WKApplicationDelegateAdaptor(TrackexWatchDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup {
            WatchStatusView(model: .shared)
                #if DEBUG
                .task { if ComplicationShots.requested { ComplicationShots.renderAll() } }
                #endif
                .onOpenURL { url in
                    if WatchLinkTarget.isPress(url) { WatchStatusModel.shared.pressFromComplication() }
                }
        }
    }
}
