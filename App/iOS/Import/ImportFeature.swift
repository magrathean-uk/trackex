import SwiftUI
import TrackexCore

/// The Import feature: Health onboarding step, the Files import screen and the launch registration of
/// Health background delivery.
enum ImportFeature: FeatureEntry {
    /// Registers Health background delivery and runs one Health import once access has been asked;
    /// before that the onboarding step does both after the prompt. Presents no UI.
    @MainActor static func launch(_ environment: AppEnvironment) {
        let runtime = ImportRuntime.shared(for: environment)
        guard runtime.access.asked else { return }
        Task { await runtime.coordinator.launch() }
    }

    @MainActor static func entry(_ environment: AppEnvironment) -> some View {
        ImportView(model: ImportModel(runtime: ImportRuntime.shared(for: environment)))
    }

    /// Placeholder kept until the shell drops the M00-T01 call shape.
    @MainActor static var entry: some View { Text("Import") }
}
