import Foundation
import TrackexCore

enum ManagedDeleteOperations {
    @TaskLocal static var current: [String] = []
}

extension HubClient {
    // MARK: Interface 5

    public func deleteDay(_ date: LocalDay) async throws -> Int {
        let body = try HubRecoveryMutation.current.map { _ in
            try JSONSerialization.data(withJSONObject: ["own_operations": ManagedDeleteOperations.current], options: [.sortedKeys])
        }
        let (_, response) = try await authorised(HubRequest(method: "DELETE", path: "/v1/days/\(date)", body: body))
        return try response.managedDeletedCount() ?? decode { try HubWire.deleted(response.body) }
    }

    public func deleteArea(_ circle: ZoneCircle) async throws -> Int {
        var fields: [String: Any] = ["lat": circle.centre.latitude, "lon": circle.centre.longitude, "radius_m": circle.radiusMetres]
        if HubRecoveryMutation.current != nil { fields["own_operations"] = ManagedDeleteOperations.current }
        let body = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        let (_, response) = try await authorised(HubRequest(method: "POST", path: "/v1/points/delete-area", body: body))
        return try response.managedDeletedCount() ?? decode { try HubWire.deleted(response.body) }
    }

    public func deleteKeys(source: PointSource, run: String, timestamps: [Date]) async throws -> DeleteKeysReply {
        guard source.isImport, OverlandCodec.isImportRunToken(run),
              (1...Contract.maxOverlandFeatures).contains(timestamps.count) else {
            throw HubError.rejected(status: 400, code: "invalid_body", message: "not an import undo")
        }
        let body = try JSONSerialization.data(
            withJSONObject: ["source": source.rawValue, "run": run, "timestamps": timestamps.map(\.utcTimestampText)],
            options: [.sortedKeys])
        let (_, response) = try await authorised(HubRequest(method: "POST", path: "/v1/points/delete-keys", body: body))
        if let managed = response.managedMutation {
            guard let deleted = try response.managedDeletedCount(), let kept = managed.kept, kept >= 0 else {
                throw HubError.malformedReply
            }
            return DeleteKeysReply(deleted: deleted, kept: kept)
        }
        return try decode { try HubWire.deleteKeysReply(response.body) }
    }
}
