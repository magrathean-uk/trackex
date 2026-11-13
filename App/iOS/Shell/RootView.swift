import SwiftUI

/// The app root: onboarding while unpaired or unfinished, otherwise the map as the root of one
/// `NavigationStack`, with no tab bar. The map's menu pushes Zones, Import and Settings and opens Sync.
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

    var body: some View {
        NavigationStack(path: $path) {
            FeatureHost.entry(MapFeature.self, model.environment)
                .environment(\.openMapMenuItem, MapMenuAction { item in open(item) })
                .navigationDestination(for: MapMenuItem.self) { item in destination(item) }
        }
        .sheet(isPresented: $showSync) {
            NavigationStack { SyncSummary(model: model) }
                .accessibilityIdentifier("sync.sheet")
                .presentationDetents([.medium, .large])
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
        // Never pushed: open(_:) routes Sync to the sheet; this case only completes the switch until M08-T09.
        case .sync: SyncSummary(model: model)
        }
    }
}

/// The outbox and deletion counts Settings already shows, until the Sync sheet (M08-T09) replaces it.
private struct SyncSummary: View {
    let model: AppModel

    var body: some View {
        Form {
            Section("Upload") {
                LabeledContent("Last upload", value: SettingsText.lastUpload(model.outboxStatus))
                LabeledContent("Queue", value: SettingsText.queue(model.outboxStatus))
                LabeledContent(
                    "Quarantined points", value: model.outboxStatus.map { "\($0.quarantinedPoints)" } ?? "-")
            }
            Section("Deletions") {
                LabeledContent(
                    "Pending deletions", value: model.outboxStatus.map { "\($0.pendingDeletions)" } ?? "-")
            }
        }
        .navigationTitle("Sync")
        .navigationBarTitleDisplayMode(.inline)
    }
}
