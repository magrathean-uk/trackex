import Foundation
import TrackexCore

/// The parts of the upload status that change what the map shows, compared as one value: an upload moves the waiting
/// points and its own time together, and that is one refresh, not two. A deletion the hub acknowledged counts by
/// itself, because the history hidden for it comes back only with a new read.
public struct MapUploadChange: Equatable, Sendable {
    private let pendingPoints: Int?
    private let lastUploadAt: Date?
    private let lastDeletionAcknowledgedAt: Date?

    public init(_ status: OutboxStatus?) {
        pendingPoints = status?.pendingPoints
        lastUploadAt = status?.lastUploadAt
        lastDeletionAcknowledgedAt = status?.lastDeletionAcknowledgedAt
    }

    /// The hub acknowledged a deletion since `previous`.
    func confirmsDeletion(since previous: MapUploadChange) -> Bool {
        lastDeletionAcknowledgedAt != nil && lastDeletionAcknowledgedAt != previous.lastDeletionAcknowledgedAt
    }
}

extension MapModel {
    /// The upload status changed. An upload shares the minute's throttle; a confirmed deletion does not wait for it,
    /// because the map hides routes and says that it waits for the hub until it has read again.
    public func refresh(after previous: MapUploadChange, to current: MapUploadChange) async {
        if current.confirmsDeletion(since: previous) { await refreshAfterImport() } else { await refreshAfterUpload() }
    }
}
