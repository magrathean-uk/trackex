import SwiftUI
import TrackexCore

enum DayFeature: FeatureEntry {
    @MainActor static func entry(_ environment: AppEnvironment) -> some View {
        DayRoot(environment: environment)
    }
}
