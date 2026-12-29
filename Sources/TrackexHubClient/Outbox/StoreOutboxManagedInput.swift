import CryptoKit
import Foundation
import TrackexCore
import TrackexStore

extension StoreOutbox {
    func requiresManagedInput(_ operation: Int64) async throws -> Bool {
        if await hub.managedHistoryKnown() { return true }
        if try await store.managedInputAttempt(for: operation) != nil { return true }
        do {
            if try await store.managedInputPosition(for: operation) != nil { return true }
        } catch StoreError.mixedInputAdmission {
            return true
        }
        return try await hub.inputUploadsUseManagedRecovery()
    }

    func sendManagedInput(_ operation: Int64) async throws {
        do {
            try await reconcileManagedInput(operation)
        } catch StoreError.mixedInputAdmission, StoreError.inputAttemptChanged {
            try await quarantineUnprovedInput(operation)
        } catch let error as HubError where error.holdsRecoveredHistory {
            // A writer can advance the boundary between status and receipt readback. Re-prove it on retry.
            try? await store.releaseHandoff(operation, mayLand: Self.mayLand(after: error))
            throw HubError.server(status: 503, code: "history_unavailable")
        } catch HubError.rejected(let status, let code, _) where !OutboxBackoff.retryableStatuses.contains(status) {
            // Split like any other batch, so one refused point does not hold the rest. Each half is a new operation and
            // reserves its own operation ID.
            try await refused(operation, code: code)
        } catch {
            try? await store.releaseHandoff(operation, mayLand: Self.mayLand(after: error))
            throw error
        }
    }

    private func reconcileManagedInput(_ operation: Int64) async throws {
        let previous = try await store.managedInputAttempt(for: operation)
        guard case .managed(let current) = try await hub.historyStatus() else {
            return try await quarantineUnprovedInput(operation)
        }
        if previous == nil, let acceptance = await hub.inputAcceptance(),
           acceptance.position.identity == current.identity, acceptance.position.generation == current.generation {
            let verified = HubInputAcceptance(position: current, recordedAtOrAfter: acceptance.recordedAtOrAfter)
            try await store.bindUnpositionedInput(operation, acceptance: verified)
        }
        if let previous {
            guard previous.position.identity == current.identity else {
                return try await quarantineUnprovedInput(operation)
            }
            if let receipt = try await hub.inputReceipt(previous.operationID, at: current) {
                guard receipt.generation == previous.position.generation,
                      receipt.revision > previous.position.revision, receipt.received == previous.received else {
                    return try await quarantineUnprovedInput(operation)
                }
                try await acknowledgeSent(operation, watchPrivacyGaps: previous.watchPrivacyGaps)
                return
            }
        }
        try await runWithBackgroundTime { [self] in
            try await sendPreparedManagedInput(operation, verifiedAt: current, checkedAttempt: previous)
        }
    }

    private func sendPreparedManagedInput(
        _ operation: Int64, verifiedAt current: HubRecoveryPosition, checkedAttempt: ManagedInputAttempt?
    ) async throws {
        let expiry = BackgroundTimeExpiry.current
        if expiry?.hasExpired == true { throw CancellationError() }
        let identity = UploadIdentity(install: deviceID)
        switch try prepareManagedInput(operation, verifiedAt: current, identity: identity, checkedAttempt: checkedAttempt) {
        case .empty:
            try await store.acknowledgeEmptyBatch(operation)
            diagnostics.record("acknowledged", operation: operation)
        case .unproved:
            try await quarantineUnprovedInput(operation)
        case .ready(let points, let saved, let prepared):
            let binding = HubRecoveryMutation(position: saved.position, operationID: saved.operationID)
            let upload = Task {
                try await HubRecoveryMutation.$current.withValue(binding) {
                    try await self.foregroundUpload(operation, points: points, identity: identity,
                                                    watchPrivacyGaps: saved.watchPrivacyGaps, prepared: prepared)
                }
            }
            expiry?.onExpiry { upload.cancel() }
            try await withTaskCancellationHandler { try await upload.value } onCancel: { upload.cancel() }
            try await acknowledgeSent(operation, watchPrivacyGaps: saved.watchPrivacyGaps)
        }
    }

    private enum ManagedInputPreparation {
        case empty
        case unproved
        /// The points, the reserved attempt and the body its digest was taken from.
        case ready([Point], ManagedInputAttempt, PreparedUpload)
    }

    private func prepareManagedInput(
        _ operation: Int64, verifiedAt current: HubRecoveryPosition, identity: UploadIdentity,
        checkedAttempt: ManagedInputAttempt?
    ) throws -> ManagedInputPreparation {
        try store.withCurrentBatchAndInput(operation) { points, pendingGaps, accepted, previous, reserve in
            guard previous == checkedAttempt else { throw StoreError.inputAttemptChanged(operation) }
            guard !points.isEmpty else { return .empty }
            guard let accepted, Self.admits(accepted, at: current) else { return .unproved }
            var encoded: PreparedUpload?
            if let previous {
                guard Self.admits(previous.position, at: current), previous.position == accepted else { return .unproved }
                if previous.received == points.count,
                   let upload = try? PreparedUpload(points, identity: identity, watchPrivacyGaps: previous.watchPrivacyGaps) {
                    if Data(SHA256.hash(data: upload.body)) == previous.bodyDigest { return .ready(points, previous, upload) }
                    // With the same gaps this is already the body of the replacement.
                    if previous.watchPrivacyGaps == pendingGaps { encoded = upload }
                }
            }
            guard let upload = encoded
                    ?? (try? PreparedUpload(points, identity: identity, watchPrivacyGaps: pendingGaps)) else {
                return .unproved
            }
            let digest = Data(SHA256.hash(data: upload.body))
            let attempt = ManagedInputAttempt(operationID: UUID().uuidString, position: accepted, bodyDigest: digest,
                                              watchPrivacyGaps: pendingGaps, received: points.count)
            try reserve(attempt)
            return .ready(points, attempt, upload)
        }
    }

    private static func admits(_ position: HubRecoveryPosition, at current: HubRecoveryPosition) -> Bool {
        position.identity == current.identity && position.generation == current.generation && position.revision <= current.revision
    }

    private func quarantineUnprovedInput(_ operation: Int64) async throws {
        // Keep the original rows and their keys. An independently admitted later batch can still proceed.
        if try await store.batchPoints(operation).isEmpty {
            try await store.acknowledgeEmptyBatch(operation)
            return
        }
        try await store.quarantine(operation, errorCode: OutboxStatus.unprovedInputCode)
        diagnostics.record("quarantined", operation: operation)
    }
}
