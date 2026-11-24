import SwiftUI
import TrackexCore

enum ZonesFeature: FeatureEntry {
    @MainActor static func entry(_ environment: AppEnvironment) -> some View {
        ZoneEditorView(
            model: ZoneEditorModel(store: environment.zones, deletions: environment.deletions),
            start: ShellLauncher.shared.model?.lastFix)
    }
}
