import Foundation
import Observation
import TrackexCore
import TrackexUI

/// Where the history on this phone came from, for Settings. The map reports it, but a tab is built only when it is
/// first chosen, so an app that opens on Settings or Days has no map to ask: until the map reports, Settings reads the
/// day index itself, as Days does.
@MainActor @Observable
final class HistoryCheck {
    private(set) var fromMap: HistoryFreshness?
    private(set) var own: HistoryFreshness?
    /// Why Settings' own read ended with nothing to show, not even a saved copy.
    private(set) var ownFailure: HistoryCacheCause?
    @ObservationIgnored private var reading = false

    var freshness: HistoryFreshness? { fromMap ?? own }
    var failure: HistoryCacheCause? { freshness == nil ? ownFailure : nil }

    func mapReports(_ value: HistoryFreshness?) {
        // The map withdrew what it showed (a recovery): an older answer of our own must not stand in for it.
        if value == nil, fromMap != nil {
            own = nil
            ownFailure = nil
        }
        fromMap = value
    }

    /// Does nothing once the map reports, or while a read runs.
    func read(_ history: any HistoryReading) async {
        guard fromMap == nil, !reading else { return }
        reading = true
        defer { reading = false }
        let read = await DaysIndexReader(history: history, today: { DaysSummary.today() }).read()
        // Settings went away while the read was out, which ends it: that says nothing about the hub.
        guard !Task.isCancelled else { return }
        own = read.value.map(Self.freshness)
        if own != nil {
            ownFailure = nil
        } else if let held = read.held {
            ownFailure = held.cause ?? .recoveryHeld
        } else {
            ownFailure = read.cause ?? .unreachable
        }
    }

    private nonisolated static func freshness(_ index: HistoryValue<[DaySummary]>) -> HistoryFreshness {
        let fromHub = index.origin == .hub
        return HistoryFreshness(
            origin: index.origin, fetchedAt: index.fetchedAt, cause: fromHub ? nil : index.cacheCause ?? .unreachable,
            partialReply: index.incomplete, lastConfirmedAt: fromHub && !index.incomplete ? index.fetchedAt : nil)
    }
}
