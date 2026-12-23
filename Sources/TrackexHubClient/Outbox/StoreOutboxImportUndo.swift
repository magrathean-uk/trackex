import TrackexCore

extension StoreOutbox {
    func sendImportUndo(_ operation: Int64) async throws {
        try await waitForLandings(operation)
        let binding = try await store.recoveryDelete(operation)
        let reply: DeleteKeysReply
        if let binding {
            guard let result = try await managedImportUndo(operation, binding: binding) else { return }
            reply = result
        } else {
            switch await deletionAdmission() {
            case .legacy:
                reply = try await applyImportUndo(operation)
            case .held, .provisional:
                throw HubError.server(status: 503, code: "history_unavailable")
            case .managed:
                // Asked for while the hub could not be reached: authorised now, at the hub's current position.
                guard case .managed(let current) = try await hub.historyStatus() else {
                    throw HubError.server(status: 503, code: "history_unavailable")
                }
                let bound = try await store.bindImportUndo(operation, position: current)
                guard let result = try await managedImportUndo(operation, binding: bound) else { return }
                reply = result
            }
        }
        noteReach(nil)
        try await step(.replied(operation))
        let recorded = binding == nil ? 0 : try await store.operation(operation)?.hubDeleted ?? 0
        try await settleDelete(operation, hubDeleted: max(0, reply.deleted - recorded), hubKept: reply.kept)
    }

    private func managedImportUndo(_ operation: Int64, binding: HubRecoveryMutation) async throws -> DeleteKeysReply? {
        let original = binding.position
        do {
            if case let .managed(current) = try await hub.historyStatus(), current.identity == original.identity,
               current.generation >= original.generation, current.revision >= original.revision {
                if let receipt = try await hub.deletionReceipt(binding.operationID, at: current) {
                    if receipt.generation == original.generation, receipt.revision > original.revision {
                        return DeleteKeysReply(deleted: receipt.removed, kept: receipt.kept)
                    }
                } else if current.generation == original.generation {
                    // The immutable point keys and import run are safe at a later revision of this generation.
                    return try await HubRecoveryMutation.$current.withValue(binding) {
                        try await applyImportUndo(operation)
                    }
                }
            }
        } catch HubError.rejected(status: 409, code: "history_recovery_changed", message: _) {
            throw HubError.server(status: 503, code: "history_unavailable")
        }
        try await store.quarantine(operation, errorCode: "history_recovery_changed")
        return nil
    }

    private func applyImportUndo(_ operation: Int64) async throws -> DeleteKeysReply {
        guard let keys = try await store.undoKeys(operation: operation) else { return DeleteKeysReply(deleted: 0, kept: 0) }
        return try await hub.deleteKeys(source: keys.source, run: keys.run, timestamps: keys.timestamps)
    }
}
