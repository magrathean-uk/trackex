import SwiftUI
import TrackexCore
import TrackexUI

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

/// Where the map's menu button leads. The shell decides how each one opens.
enum MapMenuItem: String, CaseIterable, Identifiable, Hashable, Sendable {
    case zones, importData, sync, settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .zones: "Zones"
        case .importData: "Import"
        case .sync: "Sync"
        case .settings: "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .zones: "circle.dashed"
        case .importData: "square.and.arrow.down"
        case .sync: "arrow.triangle.2.circlepath"
        case .settings: "gearshape"
        }
    }
}

/// The action the map's menu calls; the shell sets it on the map entry view.
struct MapMenuAction: Sendable {
    let perform: @MainActor @Sendable (MapMenuItem) -> Void

    @MainActor func callAsFunction(_ item: MapMenuItem) { perform(item) }
}

extension EnvironmentValues {
    /// Opens a menu item from the map. The default does nothing, so the map works without a shell.
    @Entry var openMapMenuItem = MapMenuAction { _ in }
}

/// What the shell knows that the map's status dot reads: the outbox status and whether
/// notifications are allowed.
struct MapShellStatus: Equatable, Sendable {
    var outbox: OutboxStatus?
    var notificationsAllowed = true
}

/// Tells the shell where the map's history came from, for the Sync sheet.
struct HistoryFreshnessAction: Sendable {
    let perform: @MainActor @Sendable (HistoryFreshness?) -> Void

    @MainActor func callAsFunction(_ freshness: HistoryFreshness?) { perform(freshness) }
}

extension EnvironmentValues {
    /// Set by the shell on the map entry. The default reports nothing waiting.
    @Entry var mapShellStatus = MapShellStatus()
    /// Called whenever the map's history freshness changes. The default does nothing.
    @Entry var reportHistoryFreshness = HistoryFreshnessAction { _ in }
}
