import Foundation
import TrackexCore

/// The outbox's hub deletes and their log lines (R1-ALERTS): every step of a deletion is logged with its
/// target's kind and counts only, never a day's points or an area's centre.
extension StoreOutbox {
    enum DeletionAdmission {
        case legacy
        case managed(HubRecoveryPosition)
        case provisional
        case held
    }

    func deletionAdmission() async -> DeletionAdmission {
        if await hub.managedHistoryKnown() {
            if let client = hub as? HubClient, let position = await client.savedDeletionPosition() {
                return .managed(position)
            }
            if let position = await hub.inputAcceptance()?.position { return .managed(position) }
        }
        do {
            switch try await hub.historyStatus() {
            case .legacy: return await hub.managedHistoryKnown() ? .held : .legacy
            case .managed(let position): return .managed(position)
            }
        } catch HubError.unreachable {
            return await hub.managedHistoryKnown() ? .held : .provisional
        } catch HubError.notPaired {
            return await hub.managedHistoryKnown() ? .held : .provisional
        } catch {
            return await hub.managedHistoryKnown() ? .held : .provisional
        }
    }

    // swiftlint:disable function_body_length cyclomatic_complexity
    /// Sends one delete in flight and acknowledges it on the hub's reply.
    func sendDelete(_ operation: Int64, target: DeletionTarget) async throws {
        try await waitForLandings(operation)
        diagnostics.record("delete_sending", operation: operation, fields: Self.fields(of: target))
        let binding = try await store.recoveryDelete(operation)
        let deleted: Int
        do {
            if let binding {
                guard case .managed(let current) = try await hub.historyStatus(),
                      current.identity == binding.position.identity,
                      current.generation == binding.position.generation,
                      current.revision >= binding.position.revision else {
                    try await store.quarantine(operation, errorCode: "history_recovery_changed")
                    return
                }
                if let receipt = try await hub.deletionReceipt(binding.operationID, at: current) {
                    guard receipt.generation == binding.position.generation,
                          receipt.revision > binding.position.revision else {
                        try await store.quarantine(operation, errorCode: "history_recovery_changed")
                        return
                    }
                    deleted = receipt.removed
                } else {
                    guard case .managed(let rechecked) = try await hub.historyStatus(),
                          rechecked.identity == binding.position.identity,
                          rechecked.generation == binding.position.generation,
                          rechecked.revision >= binding.position.revision else {
                        try await store.quarantine(operation, errorCode: "history_recovery_changed")
                        return
                    }
                    let ownOperations = try await deleteOwnOperations(operation, binding: binding, current: rechecked)
                    deleted = try await ManagedDeleteOperations.$current.withValue(ownOperations) {
                        try await HubRecoveryMutation.$current.withValue(binding) {
                            try await delete(target)
                        }
                    }
                }
            } else {
                switch await deletionAdmission() {
                case .legacy:
                    // DEC-064: this reply's database mark, checked before the delete is acknowledged, so a restored
                    // hub gets every other confirmed deletion and the stored points again while this one settles as usual.
                    let marks = HubStoreMarks()
                    let sentAt = now()
                    let cutoff = try await store.resendCutoff(of: operation)
                    deleted = try await HubStoreMarks.$current.withValue(marks) { try await delete(target, before: cutoff) }
                    if let mark = marks.latest { _ = try? await store.repairAfterRestore(mark, requestedAt: sentAt) }
                case .held, .provisional: throw HubError.server(status: 503, code: "history_unavailable")
                case .managed:
                    try await store.quarantine(operation, errorCode: "history_recovery_changed")
                    return
                }
            }
        } catch HubError.rejected(let status, let code, _) where status == 409 && code == "history_recovery_changed" {
            if let removed = try await recoveredDeleteReceipt(binding) {
                deleted = removed
            } else {
                try await store.quarantine(operation, errorCode: "history_recovery_changed")
                return
            }
        } catch {
            diagnostics.record("delete_failed", operation: operation, fields: diagnostics.failure(error))
            throw error
        }
        noteReach(nil)
        try await step(.replied(operation))
        let previouslyRecorded = binding == nil ? 0 : try await store.operation(operation)?.hubDeleted ?? 0
        try await settleDelete(operation, hubDeleted: max(0, deleted - previouslyRecorded))
    }

    // swiftlint:enable function_body_length cyclomatic_complexity
    private func recoveredDeleteReceipt(_ binding: HubRecoveryMutation?) async throws -> Int? {
        guard let binding else { return nil }
        guard case .managed(let current) = try await hub.historyStatus(),
              current.identity == binding.position.identity,
              current.generation == binding.position.generation else {
            throw HubError.server(status: 503, code: "history_unavailable")
        }
        guard let receipt = try await hub.deletionReceipt(binding.operationID, at: current),
              receipt.generation == binding.position.generation, receipt.revision > binding.position.revision else { return nil }
        return receipt.removed
    }

    /// The phone's uploads that landed after the delete's authorised revision. Confirmed uploads are asked for newest
    /// first: the first one within that revision settles the ones before it, so the requests grow with the uploads since
    /// that revision and the few never confirmed, not with all ever made. What a receipt settles is stored at once, so
    /// a retry asks again only for the uploads after that revision (at most 64) and those the hub has no receipt of.
    private func deleteOwnOperations(
        _ operation: Int64, binding: HubRecoveryMutation, current: HubRecoveryPosition
    ) async throws -> [String] {
        if try await store.recoveryDeleteOwnOperationsSealed(operation) {
            return try await store.recoveryDeleteOwnOperations(operation)
        }
        var unchecked = try await store.recoveryDeleteUncheckedInputs(operation)
        var own: [String] = []
        while !unchecked.isEmpty {
            let candidate = unchecked.removeFirst()
            guard let receipt = try await hub.inputReceipt(candidate, at: current) else { continue }
            guard receipt.generation == binding.position.generation else {
                throw HubError.rejected(status: 409, code: "history_recovery_changed", message: "input generation changed")
            }
            guard receipt.revision > binding.position.revision else {
                let settled = try await store.settleRecoveryDeleteInputs(operation, through: candidate)
                unchecked.removeAll { settled.contains($0) }
                continue
            }
            own.append(candidate)
            guard own.count <= 64 else {
                throw HubError.rejected(status: 409, code: "history_recovery_changed", message: "too many input operations")
            }
        }
        own.sort()
        guard case .managed(let latest) = try await hub.historyStatus(),
              latest.identity == binding.position.identity, latest.generation == binding.position.generation,
              latest.revision >= current.revision else {
            throw HubError.rejected(status: 409, code: "history_recovery_changed", message: "history recovery changed")
        }
        try await store.sealRecoveryDeleteOwnOperations(operation, ownOperations: own)
        return own
    }

    private func delete(_ target: DeletionTarget, before: Date? = nil) async throws -> Int {
        switch target {
        case .day(let day): return try await hub.deleteDay(day, before: before)
        case .area(let circle): return try await hub.deleteArea(circle, before: before)
        }
    }

    /// A delete's reply: acknowledged, or, should an upload ahead of it still be able to land (`PhoneStore
    /// .acknowledgeDelete`; `waitForLandings` normally prevents that), kept in flight and sent again once it cannot.
    /// Everything behind it waits meanwhile, since a hub without a store mark takes no time cutoff and
    /// a resend would remove newer points.
    func settleDelete(_ operation: Int64, hubDeleted: Int, hubKept: Int? = nil) async throws {
        if let again = try await store.acknowledgeDelete(operation, hubDeleted: hubDeleted, hubKept: hubKept) {
            diagnostics.record("delete_unsettled", operation: operation, fields: [
                "hub_deleted": .int(hubDeleted), "seconds": .double(max(0, again.timeIntervalSince(now())))
            ])
            scheduleStaleCheck(in: max(0, again.timeIntervalSince(now())))
            throw OutboxWaiting()
        }
        diagnostics.record("acknowledged", operation: operation, fields: ["hub_deleted": .int(hubDeleted)])
    }

    /// Before a delete or an import undo is sent (round 3): while an upload ahead of it may still land, by the stored
    /// deadline, it is not sent at all and a flush is scheduled for then; the same after a relaunch.
    func waitForLandings(_ operation: Int64) async throws {
        try await reconcileCancellations()
        guard let until = try await store.landingDeadline(beforeDelete: operation) else { return }
        let wait = max(0, until.timeIntervalSince(now()))
        diagnostics.record("delete_held", operation: operation, fields: ["seconds": .double(wait)])
        scheduleStaleCheck(in: wait)
        throw OutboxWaiting()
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
