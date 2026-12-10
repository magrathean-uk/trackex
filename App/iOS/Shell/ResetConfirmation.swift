import Foundation
import TrackexWatchSync

/// The Reset Trackex confirmation: what is erased and how many points have not reached the hub yet.
@MainActor
enum ResetConfirmation {
    /// Points in the phone's outbox plus the Watch's unacknowledged points, when its last report is still current.
    static func waitingPoints(model: AppModel) async -> Int {
        let watch = ReceivedWatchContextStore().load()
        var watchPoints = 0
        if let watch, let count = watch.waitingPoints, let floor = watch.ackedSeq,
           let acknowledged = try? await model.environment.pointSink.ackedSeq(installID: watch.installID), acknowledged <= floor {
            watchPoints = count
        }
        let phonePoints = (try? await model.services.outbox.status().pendingPoints) ?? model.outboxStatus?.pendingPoints ?? 0
        let (total, overflow) = phonePoints.addingReportingOverflow(watchPoints)
        return overflow ? .max : total
    }

    static func message(waitingPoints: Int) -> String {
        let summary = "This erases history, zones and their iCloud Keychain copy, hub pairing and settings on this iPhone. "
            + "Other devices running Trackex can write their zones back. "
            + "It also erases Trackex data on your Apple Watch. Data on your hub is kept."
        guard waitingPoints > 0 else { return summary }
        let warning = waitingPoints == 1
            ? "1 point is still waiting to reach your hub and will be erased."
            : "\(waitingPoints.formatted()) points are still waiting to reach your hub and will be erased."
        return "\(summary)\n\n\(warning)"
    }
}
