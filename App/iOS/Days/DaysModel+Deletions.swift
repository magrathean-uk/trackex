import Foundation
import TrackexCore

extension DaysModel {
    /// The history changed somewhere (a deletion, a refresh on another tab): a local deletion leaves the
    /// shown snapshot at once, offline included, then everything is read again.
    func historyChanged(deletion target: DeletionTarget?) async {
        if let target { applyLocalDeletion(target) }
        await load()
    }

    /// Days with a deletion not yet confirmed, and whether any area deletion is unconfirmed.
    func pendingDeletions() async -> (days: Set<LocalDay>, area: Bool) {
        guard let deletions, let pending = try? await deletions.pending() else { return ([], false) }
        var days = Set<LocalDay>()
        var area = false
        for ticket in pending {
            switch ticket.target {
            case let .day(date): days.insert(date)
            case .area: area = true
            }
        }
        return (days, area)
    }

    static func updating(_ day: DaySummary) -> DaySummary {
        var day = day
        day.figuresPending = true
        return day
    }
}
