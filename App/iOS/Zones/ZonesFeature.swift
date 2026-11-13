import SwiftUI
import TrackexCore

enum ZonesFeature: FeatureEntry {
    @MainActor static func entry(_ environment: AppEnvironment) -> some View {
        ZoneEditorView(model: ZoneEditorModel(store: environment.zones, deletions: environment.deletions))
    }

    /// Placeholder kept until the shell passes its `AppEnvironment` (M03-T09).
    @MainActor static var entry: some View { Text("Zones") }
}
