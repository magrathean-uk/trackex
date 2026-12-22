import SwiftUI
import TrackexCore
import TrackexUI

enum MapFeature: FeatureEntry {
    @MainActor static func entry(_ environment: AppEnvironment) -> some View {
        MapRoot(environment: environment)
    }
}

extension EnvironmentValues {
    /// The day the map, Days or Settings opened through the `DayFeature` entry. They set it on the pushed
    /// entry view; the day screen reads it with `@Environment(\.openedDay)`.
    @Entry var openedDay: LocalDay?
    /// The screen that pushed the day, so its deletion panel names where Back returns to.
    @Entry var dayOrigin = DayOrigin.map
}

/// Where a Day was opened from; Back and a confirmed deletion return there.
enum DayOrigin: Sendable, Equatable {
    case map, days, chooser(ChooseDayPurpose)

    var backTitle: String {
        switch self {
        case .map: "Back to map"
        case .days: "Back to Days"
        case .chooser(.delete): "Back to Delete a day"
        case .chooser(.export): "Back to Export a day"
        }
    }
}

/// What the shell knows that the map reads: the outbox status (a new upload refreshes the history), a lost
/// pairing, whether notifications are allowed and whether recording is held for unsettled zones.
struct MapShellStatus: Equatable, Sendable {
    var outbox: OutboxStatus?
    var pairingLoss: PairingLoss?
    var isPaired = false
    var notificationsAllowed = true
    /// Recording is held until the zones are settled (DEC-062, U-F6): the map says so quietly.
    var recordingHeld = false
}

/// Tells the shell where the map's history came from, for Settings > Upload details.
struct HistoryFreshnessAction: Sendable {
    let perform: @MainActor @Sendable (HistoryFreshness?) -> Void

    @MainActor func callAsFunction(_ freshness: HistoryFreshness?) { perform(freshness) }
}

extension EnvironmentValues {
    /// Set by the shell on the map entry. The default reports nothing waiting.
    @Entry var mapShellStatus = MapShellStatus()
    /// Called whenever the map's history freshness changes. The default does nothing.
    @Entry var reportHistoryFreshness = HistoryFreshnessAction { _ in }
    /// How much of the map's bottom the Pair card covers (its height and the gap under it), measured by the card
    /// itself so the map's controls sit above it. Zero while no card shows.
    @Entry var mapPairCardInset: CGFloat = 0
}
