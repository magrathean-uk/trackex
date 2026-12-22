import Foundation
import TrackexCore
import TrackexWatchSync

/// The Reset Trackex confirmation: what is erased and how many points have not reached the hub yet. The
/// figures and words are `ResetPreflight`; this reads the stores it needs.
@MainActor
enum ResetConfirmation {
    /// The phone's queue (read now, else the last status, else unknown) and the Watch's last report, kept apart
    /// so an unreadable figure is never shown as zero.
    static func preflight(model: AppModel) async -> ResetPreflight {
        var phone = ResetPreflight.Count.unavailable
        var refused = 0
        if let status = try? await model.services.outbox.status() {
            phone = .confirmed(status.pendingPoints)
            refused = status.quarantinedPoints
        } else if let cached = model.outboxStatus {
            phone = .lastKnown(cached.pendingPoints)
        }
        var report: (points: Int?, floor: Int?)?
        var acknowledged: Int?
        if let context = ReceivedWatchContextStore().load() {
            report = (context.waitingPoints, context.ackedSeq)
            acknowledged = try? await model.environment.pointSink.ackedSeq(installID: context.installID)
        }
        return ResetPreflight(
            phone: phone, refused: refused, watch: ResetPreflight.watchCount(report: report, acknowledged: acknowledged))
    }

    /// The message for a known phone queue only; kept for callers that have a count and nothing else.
    static func message(waitingPoints: Int) -> String {
        ResetPreflight(phone: .confirmed(waitingPoints)).message
    }
}
