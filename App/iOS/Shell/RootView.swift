import SwiftUI

/// The app root: onboarding while unpaired or unfinished, otherwise the main tabs, each a feature entry.
struct RootView: View {
    let model: AppModel

    var body: some View {
        switch model.router.route {
        case .loading:
            ProgressView()
        case .onboarding:
            NavigationStack { OnboardingView(model: model) }
        case .main:
            MainTabs(model: model)
        }
    }
}

private struct MainTabs: View {
    let model: AppModel

    var body: some View {
        TabView {
            Tab("Map", systemImage: "map") { FeatureHost.entry(MapFeature.self, model.environment) }
            Tab("Zones", systemImage: "circle.dashed") {
                NavigationStack { FeatureHost.entry(ZonesFeature.self, model.environment) }
            }
            Tab("Import", systemImage: "square.and.arrow.down") {
                NavigationStack { FeatureHost.entry(ImportFeature.self, model.environment) }
            }
            Tab("Settings", systemImage: "gearshape") {
                NavigationStack { SettingsScreen(model: model) }
            }
        }
    }
}
