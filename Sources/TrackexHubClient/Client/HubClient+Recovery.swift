import Foundation
import TrackexCore

extension HubClient {
    public func historyStatus() async throws -> HubHistoryStatus {
        let request = HubRequest(method: "GET", path: "/v1/history/status", recoveryAware: true)
        let (credential, response) = try await authorised(request, accepting: [404, 503])
        if response.status == 503 {
            let error = failure(response, bearerRoute: true)
            if error.holdsRecoveredHistory { try markHistoryHeld(ifStill: credential) }
            throw error
        }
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
    }

    public func deletionReceipt(_ operationID: String, at expected: HubRecoveryPosition) async throws -> HubDeletionReceipt? {
        guard OverlandCodec.isImportRunToken(operationID) else { throw HubError.malformedReply }
        let request = HubRequest(method: "GET", path: "/v1/history/deletions/\(operationID)")
        let (_, response) = try await HubRecoveryRead.$position.withValue(expected) {
            try await authorised(request, accepting: [404])
        }
        if response.status == 404 {
            guard case .rejected(status: 404, code: "not_found", message: _) = failure(response, bearerRoute: true) else {
                throw HubError.malformedReply
            }
            return nil
        }
        guard response.status == 200, let receipt = try? JSONDecoder().decode(HubDeletionReceipt.self, from: response.body),
              receipt.recoveryID == expected.identity, receipt.operationID == operationID,
              receipt.generation <= expected.generation, receipt.generation <= receipt.revision,
              receipt.revision <= expected.revision, min(receipt.removed, receipt.suppressed, receipt.kept) >= 0
        else { throw HubError.malformedReply }
        return receipt
    }
}

extension HubTransportResponse {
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
