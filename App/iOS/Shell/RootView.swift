import SwiftUI
import TrackexUI

/// The app root: onboarding while unpaired or unfinished, otherwise the map as the root of one
/// `NavigationStack`, with no tab bar. The map's menu pushes Zones, Import and Settings; it and the
/// map's status dot open the Sync sheet.
struct RootView: View {
    let model: AppModel

    var body: some View {
        switch model.router.route {
        case .loading:
            ProgressView()
        case .onboarding:
            NavigationStack { OnboardingView(model: model) }
        case .main:
            MainStack(model: model)
        }
    }
}

private struct MainStack: View {
    let model: AppModel
    @State private var path: [MapMenuItem] = []
    @State private var showSync = false
    @State private var historyFreshness: HistoryFreshness?

    var body: some View {
        NavigationStack(path: $path) {
            FeatureHost.entry(MapFeature.self, model.environment)
                .environment(\.openMapMenuItem, MapMenuAction { item in open(item) })
                .environment(\.mapShellStatus, MapShellStatus(
                    outbox: model.outboxStatus, notificationsAllowed: model.notificationAnswer != .refused))
                .environment(\.reportHistoryFreshness, HistoryFreshnessAction { historyFreshness = $0 })
                .navigationDestination(for: MapMenuItem.self) { item in destination(item) }
        }
        .sheet(isPresented: $showSync) {
            NavigationStack { SyncSheet(model: model, history: historyFreshness) }
                .accessibilityIdentifier("sync.sheet")
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(Color.surfaceBase)
        }
    }

    private func open(_ item: MapMenuItem) {
        if item == .sync {
            showSync = true
        } else {
            path.append(item)
        }
    }

    @ViewBuilder private func destination(_ item: MapMenuItem) -> some View {
        switch item {
        case .zones: FeatureHost.entry(ZonesFeature.self, model.environment)
        case .importData: FeatureHost.entry(ImportFeature.self, model.environment)
        case .settings: SettingsScreen(model: model)
        // Never pushed: open(_:) routes Sync to the sheet; this case only completes the switch.
        case .sync: SyncSheet(model: model, history: historyFreshness)
        }
    }
}
