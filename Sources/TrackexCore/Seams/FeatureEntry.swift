#if canImport(SwiftUI)
import SwiftUI

/// The signature every iOS feature folder's entry type adopts (`WatchFeature`, `ZonesFeature`,
/// `MapFeature`, `DayFeature`, `ImportFeature` in `App/iOS/<Name>/<Name>Feature.swift`). The shell
/// calls only these two members.
@MainActor
public protocol FeatureEntry {
    associatedtype Entry: View

    /// Called once per process launch from the app delegate's `didFinishLaunching`, background
    /// relaunches included, before any scene exists. Starts background work (context publisher,
    /// Health background delivery); must not present UI.
    static func launch(_ environment: AppEnvironment)

    /// The feature's root view.
    static func entry(_ environment: AppEnvironment) -> Entry
}

extension FeatureEntry {
    public static func launch(_ environment: AppEnvironment) {}
}
#endif
