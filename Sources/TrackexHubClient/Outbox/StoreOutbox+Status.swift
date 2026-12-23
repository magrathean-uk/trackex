import TrackexCore
import TrackexStore

extension StoreOutbox {
    /// The store's counts, with the points this phone holds back because the hub could not prove that it may take
    /// them told apart from those the hub refused. The operations are read only while there are such points.
    static func status(of store: PhoneStore) async throws -> OutboxStatus {
        var status = try await store.outboxStatus()
        guard status.quarantineReasons.contains(OutboxStatus.unprovedInputCode) else { return status }
        let unproved = try await store.operations()
            .filter { $0.state == .quarantined && $0.errorCode == OutboxStatus.unprovedInputCode }
            .reduce(0) { $0 + $1.pointCount }
        // Two reads: a change between them must not count more held points than there are.
        status.unprovedPoints = min(unproved, max(0, status.quarantinedPoints - status.deletedAreaPoints))
        return status
    }
}
