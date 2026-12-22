import Foundation
import TrackexCore

enum ManagedDeleteOperations {
    @TaskLocal static var current: [String] = []
}

extension HubClient {
    // MARK: Interface 5

    public func deleteDay(_ date: LocalDay) async throws -> Int { try await deleteDay(date, before: nil) }

    public func deleteArea(_ circle: ZoneCircle) async throws -> Int { try await deleteArea(circle, before: nil) }

    /// `before` becomes `"before_ms"` (issue #216): a plain hub removes only points recorded before it. A managed
    /// deletion has no cutoff (its receipts and own-operation list decide what a restore keeps), so one is refused.
    public func deleteDay(_ date: LocalDay, before: Date?) async throws -> Int {
        let body: Data?
        if HubRecoveryMutation.current != nil {
            try Self.requirePlain(before)
            body = try JSONSerialization.data(
                withJSONObject: ["own_operations": ManagedDeleteOperations.current], options: [.sortedKeys])
        } else {
            body = try before.map {
                let milliseconds = Int64(($0.timeIntervalSince1970 * 1000).rounded())
                return try JSONSerialization.data(withJSONObject: ["before_ms": milliseconds], options: [.sortedKeys])
            }
        }
        let (_, response) = try await authorised(HubRequest(method: "DELETE", path: "/v1/days/\(date)", body: body))
        return try response.managedDeletedCount() ?? decode { try HubWire.deleted(response.body) }
    }

    public func deleteArea(_ circle: ZoneCircle, before: Date?) async throws -> Int {
        var fields: [String: Any] = ["lat": circle.centre.latitude, "lon": circle.centre.longitude, "radius_m": circle.radiusMetres]
        if HubRecoveryMutation.current != nil {
            try Self.requirePlain(before)
            fields["own_operations"] = ManagedDeleteOperations.current
        } else if let before {
            fields["before_ms"] = Int64((before.timeIntervalSince1970 * 1000).rounded())
        }
        let body = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        let (_, response) = try await authorised(HubRequest(method: "POST", path: "/v1/points/delete-area", body: body))
        return try response.managedDeletedCount() ?? decode { try HubWire.deleted(response.body) }
    }

    private static func requirePlain(_ before: Date?) throws {
        guard before == nil else { throw HubError.rejected(status: 400, code: "invalid_body", message: "no cutoff on a managed hub") }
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
