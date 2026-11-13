import SwiftUI

@main
struct TrackexApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(model: AppModel.shared)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: AppModel.shared.sceneBecameActive()
            case .background: AppModel.shared.sceneEnteredBackground()
            default: break
            }
        }
    }
}
