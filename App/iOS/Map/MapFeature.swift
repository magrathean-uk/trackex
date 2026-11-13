import SwiftUI
import TrackexCore

enum MapFeature: FeatureEntry {
    @MainActor static func entry(_ environment: AppEnvironment) -> some View {
        MapRoot(environment: environment)
    }
}

extension EnvironmentValues {
    /// The day the map opened through the `DayFeature` entry. The map sets it on the pushed entry
    /// view; the day screen reads it with `@Environment(\.openedDay)`.
    @Entry var openedDay: LocalDay?
}
