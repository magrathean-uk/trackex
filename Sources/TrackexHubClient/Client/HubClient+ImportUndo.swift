import Foundation
import TrackexCore

extension HubClient {
    /// Whether the paired hub can undo an import (#217): it has `POST /v1/points/delete-keys`. The probe sends an
    /// empty object, which that route refuses as 400 `invalid_body` before touching anything; a hub from before import
    /// undo answers 404 `not_found` (or 405). Any failure to get an answer throws.
    public func supportsImportUndo() async throws -> Bool {
        let request = HubRequest(method: "POST", path: "/v1/points/delete-keys", body: Data("{}".utf8))
        do {
            let (_, response) = try await authorised(request, accepting: [400, 404, 405, 422])
            return response.status != 404 && response.status != 405
        } catch HubError.server(status: 503, code: "history_unavailable") {
            if case .managed = try await historyStatus() { return true }
            throw HubError.server(status: 503, code: "history_unavailable")
        }
    }
}
