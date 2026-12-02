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
