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
        guard runtime.access.asked, runtime.healthConfirmed else { return }
        let model = runtime.model
        Task {
            // The handler goes in first, so a long first run shows its progress from the start.
            await model.attachProgress()
            await runtime.coordinator.launch()
        }
    }

    @MainActor static func entry(_ environment: AppEnvironment) -> some View {
        ImportView(model: ImportRuntime.shared(for: environment).model)
    }

    /// Placeholder kept until the shell drops the M00-T01 call shape.
    @MainActor static var entry: some View { Text("Import") }
}
