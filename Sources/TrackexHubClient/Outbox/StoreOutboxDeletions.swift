import Foundation
import TrackexCore

/// The outbox's hub deletes and their log lines (R1-ALERTS): every step of a deletion is logged with its
/// target's kind and counts only, never a day's points or an area's centre.
extension StoreOutbox {
    /// Sends one delete in flight and acknowledges it on the hub's reply.
    func sendDelete(_ operation: Int64, target: DeletionTarget) async throws {
        diagnostics.record("delete_sending", operation: operation, fields: Self.fields(of: target))
        let deleted: Int
        do {
            switch target {
            case .day(let day): deleted = try await hub.deleteDay(day)
            case .area(let circle): deleted = try await hub.deleteArea(circle)
            }
        } catch {
            diagnostics.record("delete_failed", operation: operation, fields: diagnostics.failure(error))
            throw error
        }
        noteReach(nil)
        try await step(.replied(operation))
        try await store.acknowledgeDelete(operation, hubDeleted: deleted)
        diagnostics.record("acknowledged", operation: operation, fields: ["hub_deleted": .int(deleted)])
    }

    /// A failed pass ends the drain, unless a backoff-clearing flush (the app opened, an upload session
    /// event) joined it meanwhile: then the backoff goes and the queue is tried again at once.
    func takeRerunAfterFailure() -> Bool {
        guard rerunClearsBackoff else { return false }
        rerunClearsBackoff = false
        diagnostics.record("rerun_after_failure")
        clearBackoff()
        rerun = true
        return true
    }

    /// Logs a local deletion step: `deletion_queued` once the store committed it, `deletion_failed` when it
    /// did not.
    nonisolated func recordDeletion(
        _ event: String, target: DeletionTarget, ticket: DeletionTicket? = nil, error: (any Error)? = nil
    ) {
        var fields = Self.fields(of: target)
        if let ticket { fields["local_deleted"] = .int(ticket.localDeleted) }
        if let error {
            let error = error as NSError
            fields["error_domain"] = .string(error.domain)
            fields["error_code"] = .int(error.code)
        }
        diagnostics.record(event, operation: ticket?.id.rawValue, fields: fields)
    }

    static func fields(of target: DeletionTarget) -> [String: DiagnosticsValue] {
        switch target {
        case .day: ["target": .string("day")]
        case .area: ["target": .string("area")]
        }
    }
}
