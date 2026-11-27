import SwiftUI
import TrackexCore

/// The Import feature: Health onboarding step, the Files import screen and the launch registration of
/// Health background delivery.
enum ImportFeature: FeatureEntry {
    /// Registers Health background delivery and runs one Health import once Health importing is confirmed
    /// (`HealthConfirmation`); before that the Import screen registers it when a confirmed preview's run
    /// starts. Presents no UI.
    @MainActor static func launch(_ environment: AppEnvironment) {
        let runtime = ImportRuntime.shared(for: environment)
        // Sample data (item 12G): no Health registration or run until it is left.
        guard runtime.access.asked, runtime.healthConfirmed, !runtime.sampleOn else { return }
        let model = runtime.model
        Task {
            // The handler goes in first, so a long first run shows its progress from the start.
            await model.attachProgress()
            await runtime.coordinator.launch()
        }
    }

    /// A hub was paired: the Health catch-up the unpaired gate deferred runs now, through the same gates, once Health
    /// importing is confirmed (round 3). Nothing during sample data.
    @MainActor static func hubPaired(_ environment: AppEnvironment) {
        let runtime = ImportRuntime.shared(for: environment)
        guard runtime.access.asked, !runtime.sampleOn else { return }
        let confirmed = runtime.healthConfirmed
        Task { await runtime.coordinator.hubPaired(healthConfirmed: confirmed) }
    }

    @MainActor static func entry(_ environment: AppEnvironment) -> some View {
        ImportView(model: ImportRuntime.shared(for: environment).model)
    }
}
