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
}
