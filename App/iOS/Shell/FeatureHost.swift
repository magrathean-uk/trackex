import SwiftUI
import TrackexCore

/// The shell's only way into a feature folder: `launch` and `entry(_:)` of `FeatureEntry`.
///
/// Each feature type is reached through its metatype, so the shell compiles both before and after the
/// feature task replaces its M00-T01 stub with a `FeatureEntry` adoption (swift-seams, "Feature entries");
/// a stub that does not adopt it yet launches nothing and shows a placeholder.
@MainActor
enum FeatureHost {
    /// The features the shell launches from `didFinishLaunching`, in this order.
    static let launched: [Any.Type] = [WatchFeature.self, ZonesFeature.self, MapFeature.self, ImportFeature.self]

    static func launchAll(_ environment: AppEnvironment) {
        for feature in launched { launch(feature, environment) }
    }

    static func launch(_ feature: Any.Type, _ environment: AppEnvironment) {
        guard let entry = feature as? any FeatureEntry.Type else { return }
        entry.launch(environment)
    }

    static func adopts(_ feature: Any.Type) -> Bool { feature is any FeatureEntry.Type }

    static func entry(_ feature: Any.Type, _ environment: AppEnvironment) -> AnyView {
        guard let entry = feature as? any FeatureEntry.Type else {
            return AnyView(ContentUnavailableView("Not available yet", systemImage: "hammer"))
        }
        return view(of: entry, environment)
    }

    private static func view<F: FeatureEntry>(of feature: F.Type, _ environment: AppEnvironment) -> AnyView {
        AnyView(F.entry(environment))
    }
}
