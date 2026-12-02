import Foundation
import TrackexCore

extension HubClient {
    func failure(_ response: HubTransportResponse, bearerRoute: Bool) -> HubError {
        let envelope = try? HubWire.errorEnvelope(response.body)
        switch response.status {
        case 401 where bearerRoute:
            return .unauthorized
        case 400..<500:
            return .rejected(status: response.status, code: envelope?.code ?? "unknown", message: envelope?.message ?? "")
        default:
            return .server(status: response.status, code: envelope?.code)
        }
    }

    func recordRecoveryFailure(_ response: HubTransportResponse, from credential: HubDeviceCredential) -> HubError {
        let error = failure(response, bearerRoute: true)
        if case .server(status: 503, code: "history_unavailable") = error { try? markHistoryHeld(ifStill: credential) }
        return error
    }

    public func historyStatus() async throws -> HubHistoryStatus {
        let request = HubRequest(method: "GET", path: "/v1/history/status", recoveryAware: true)
        let (credential, response) = try await authorised(request, accepting: [404, 503])
        if response.status == 503 {
            let error = failure(response, bearerRoute: true)
            if error.holdsRecoveredHistory { try markHistoryHeld(ifStill: credential) }
            throw error
        }
        do {
            let position = try response.recoveryPosition()
            let status: HubHistoryStatus
            if response.status == 404, position == nil,
               case .rejected(status: 404, code: "not_found", message: _) = failure(response, bearerRoute: true) {
                status = .legacy
            } else {
                guard response.status == 200, let position else { throw HubError.malformedReply }
                status = .managed(position)
            }
            try recordHistoryStatus(status, ifStill: credential)
            return status
        } catch {
            invalidateInputPosition(ifStill: credential)
            throw error
        }
    }

    public func deletionReceipt(_ operationID: String, at expected: HubRecoveryPosition) async throws -> HubDeletionReceipt? {
        guard OverlandCodec.isImportRunToken(operationID) else { throw HubError.malformedReply }
        let request = HubRequest(method: "GET", path: "/v1/history/deletions/\(operationID)")
        let (_, response) = try await HubRecoveryRead.$position.withValue(expected) {
            try await authorised(request, accepting: [404])
        }
        let head = try response.recoveryPosition() ?? expected
        if response.status == 404 {
            guard case .rejected(status: 404, code: "not_found", message: _) = failure(response, bearerRoute: true) else {
                throw HubError.malformedReply
            }
            return nil
        }
        guard response.status == 200, let receipt = try? JSONDecoder().decode(HubDeletionReceipt.self, from: response.body),
              receipt.recoveryID == expected.identity, receipt.operationID == operationID,
              receipt.generation <= expected.generation, receipt.generation <= receipt.revision,
              receipt.revision <= head.revision, min(receipt.removed, receipt.suppressed, receipt.kept) >= 0
        else { throw HubError.malformedReply }
        return receipt
    }

    public func inputReceipt(_ operationID: String, at expected: HubRecoveryPosition) async throws -> HubInputReceipt? {
        guard OverlandCodec.isImportRunToken(operationID) else { throw HubError.malformedReply }
        let request = HubRequest(method: "GET", path: "/v1/history/inputs/\(operationID)")
        let (_, response) = try await HubRecoveryRead.$position.withValue(expected) {
            try await authorised(request, accepting: [404])
        }
        let head = try response.recoveryPosition() ?? expected
        if response.status == 404 {
            guard case .rejected(status: 404, code: "not_found", message: _) = failure(response, bearerRoute: true) else {
                throw HubError.malformedReply
            }
            return nil
        }
        guard response.status == 200, let receipt = try? JSONDecoder().decode(HubInputReceipt.self, from: response.body),
              receipt.recoveryID == expected.identity, receipt.operationID == operationID,
              receipt.generation <= expected.generation, receipt.generation <= receipt.revision,
              receipt.revision > 0, receipt.revision <= head.revision,
              min(receipt.received, receipt.added, receipt.droppedDeleted, receipt.breaks) >= 0,
              receipt.added <= receipt.received, receipt.droppedDeleted <= receipt.received - receipt.added,
              receipt.breaks <= receipt.received
        else { throw HubError.malformedReply }
        return receipt
    }

    func recoveryRequest(_ request: HubRequest) async throws -> HubRequest {
        var request = request
        if request.isHistoryRead { request.historyPosition = HubRecoveryRead.position }
        if request.isHistoryMutation {
            if let binding = HubRecoveryMutation.current {
                guard OverlandCodec.isImportRunToken(binding.operationID) else { throw HubError.malformedReply }
                request.historyPosition = binding.position
                request.operationID = binding.operationID
            } else if await managedHistoryKnown() {
                throw HubError.server(status: 503, code: "history_unavailable")
            }
        }
        return request
    }
}

extension HubTransportResponse {
    func managedDeletedCount() throws -> Int? {
        guard let managedMutation else { return nil }
        guard let deleted = managedMutation.deleted, deleted >= 0 else { throw HubError.malformedReply }
        return deleted
    }

    func verifyRecovery(of request: HubRequest) throws -> ManagedMutationReply? {
        let changed = HubError.rejected(status: 409, code: "history_recovery_changed", message: "history recovery changed")
        guard let expected = request.historyPosition, let served = try recoveryPosition() else { throw changed }
        if let operationID = request.operationID {
            guard served.identity == expected.identity, served.generation == expected.generation,
                  served.revision >= expected.revision else { throw changed }
            guard let receipt = try? JSONDecoder().decode(ManagedMutationReply.self, from: body), receipt.receiptID == operationID,
                  receipt.appliedRevision > 0, receipt.appliedRevision <= served.revision else { throw HubError.malformedReply }
            if request.path.hasPrefix("/v1/days/") || request.path == "/v1/points/delete-area" {
                guard receipt.appliedRevision > expected.revision else { throw HubError.malformedReply }
            }
            return receipt
        } else if request.isContinuation ? served != expected : !expected.admitsFreshRead(servedAt: served) {
            // A fresh read is served at the hub's current head, which an upload landing meanwhile moves on; a
            // cursor or validator is valid only at the revision it was issued at.
            throw changed
        }
        return nil
    }

    func recoveryPosition() throws -> HubRecoveryPosition? {
        if recoveryIdentity == nil, recoveryGeneration == nil, historyRevision == nil { return nil }
        guard let identity = recoveryIdentity, OverlandCodec.isImportRunToken(identity),
              let generationHeader = recoveryGeneration, let generation = UInt64(generationHeader),
              let revisionHeader = historyRevision, let revision = UInt64(revisionHeader),
              String(generation) == generationHeader, String(revision) == revisionHeader,
              generation <= revision, revision <= UInt64(Int64.max)
        else { throw HubError.malformedReply }
        return HubRecoveryPosition(identity: identity, generation: generation, revision: revision)
    }
}

struct ManagedMutationReply: Decodable, Sendable {
    let receiptID: String
    let appliedRevision: UInt64
    let result: String?
    let received: Int?
    let deleted: Int?
    let kept: Int?

    enum CodingKeys: String, CodingKey {
        case receiptID = "receipt_id"
        case appliedRevision = "applied_revision"
        case result, received, deleted, kept
    }
}
