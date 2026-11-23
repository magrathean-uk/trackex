import Foundation
import TrackexCore
import TrackexStore

/// Refusals, "Send again" and the zone hold of `StoreOutbox`.
extension StoreOutbox {
    /// A permanent refusal of an operation, from every send path (foreground, background completion,
    /// unverified resend, stale rescue). A batch of several points is split in halves, so the good
    /// points are sent and only the refused ones stay held (`PhoneStore.splitRefusedBatch` bounds the
    /// splitting); a batch a deletion has emptied meanwhile is retired, since the hub accepted none of
    /// it and nothing is left to hold; anything else is quarantined with the hub's code.
    func refused(_ operation: Int64, code: String) async throws {
        if try await store.splitRefusedBatch(operation) {
            diagnostics.record("batch_split", operation: operation)
        } else if case .batch? = try await store.operation(operation)?.kind,
                  try await store.batchPoints(operation).isEmpty {
            try await store.acknowledgeEmptyBatch(operation)
            diagnostics.record("acknowledged", operation: operation)
        } else {
            try await store.quarantine(operation, errorCode: code)
            diagnostics.record("quarantined", operation: operation)
        }
    }

    /// "Send again": moves every quarantined batch back to the queue once, as a new operation in its
    /// old place, and flushes. Quarantined deletes stay held with their reason. The flush keeps an
    /// active backoff (the scheduled retry sends then); otherwise a drain starts or the running one
    /// reads the queue again. A batch the hub refuses again is split or quarantined again with its new
    /// code. Returns how many batches moved.
    @discardableResult
    public func sendQuarantinedAgain() async throws -> Int {
        let moved = try await store.requeueQuarantined()
        guard moved > 0 else { return 0 }
        signals.send()
        await flush(trigger: .sendAgain)
        return moved
    }

    /// Points wait until the zones are settled; the gate's release starts a flush.
    func heldForZones() -> Bool {
        diagnostics.record("held_for_zones", fields: [:])
        return true
    }
}
