import TrackexCore

/// The shell's only way into a feature folder: `launch` and `entry(_:)` of `FeatureEntry` (swift-seams, "Feature
/// entries"). A feature that does not adopt it fails the build.
@MainActor
enum FeatureHost {
    /// The features the shell launches from `didFinishLaunching`, in this order.
    static let launched: [any FeatureEntry.Type] = [
        WatchFeature.self, ZonesFeature.self, MapFeature.self, ImportFeature.self
    ]

    static func launchAll(_ environment: AppEnvironment) {
        for feature in launched { feature.launch(environment) }
    }

    static func entry<Feature: FeatureEntry>(_ feature: Feature.Type, _ environment: AppEnvironment) -> Feature.Entry {
        Feature.entry(environment)
    }
}
