import Foundation

public struct OutboxStatus: Sendable, Hashable {
    /// Points with a pending-upload row (not yet confirmed by the hub).
    public var pendingPoints: Int
    /// Operations waiting or in flight, batches and deletions together.
    public var queuedOperations: Int
    /// Operations the hub refused as invalid; kept with their points, never deleted.
    public var quarantinedOperations: Int
    public var quarantinedPoints: Int
    /// Queued and in-flight deletions.
    public var pendingDeletions: Int
    /// When the hub last acknowledged an upload of points. A deletion's acknowledgement does not move it.
    public var lastUploadAt: Date?
    /// When the hub last acknowledged a deletion; nil when none has been.
    public var lastDeletionAcknowledgedAt: Date?
    /// The hub's error codes of the quarantined operations, each once, in the order they were refused.
    public var quarantineReasons: [String]
    /// The part of `quarantinedPoints` a later area delete holds back (`deletedAreaCode`): never sent, so not refused.
    public var deletedAreaPoints: Int
    /// Quarantined import undos. They carry no points.
    public var quarantinedUndos: Int
    /// The part of `quarantinedPoints` this phone holds because the hub could not prove that it may take them
    /// (`unprovedInputCode`): never sent, so not refused.
    public var unprovedPoints: Int
    /// Since when every send has failed to reach the hub; nil once one reached it. Part of the status so that the
    /// status stream also reports an outage that changes no count.
    public var unreachableSince: Date?

    /// The reason of points held back because a later area delete covers them. The hub did not refuse them.
    public static let deletedAreaCode = "deleted_area"
    /// The reason of points recorded before the boundary a hub with managed history can prove. This phone holds them
    /// without sending them.
    public static let unprovedInputCode = "input_recovery_unproved"

    /// The latest acknowledgement of any kind: what the hub last confirmed, points or deletions.
    public var lastAcknowledgementAt: Date? {
        [lastUploadAt, lastDeletionAcknowledgedAt].compactMap { $0 }.max()
    }

    public init(
        pendingPoints: Int = 0, queuedOperations: Int = 0, quarantinedOperations: Int = 0,
        quarantinedPoints: Int = 0, pendingDeletions: Int = 0, lastUploadAt: Date? = nil,
        lastDeletionAcknowledgedAt: Date? = nil, quarantineReasons: [String] = [],
        deletedAreaPoints: Int = 0, quarantinedUndos: Int = 0, unprovedPoints: Int = 0,
        unreachableSince: Date? = nil
    ) {
        self.pendingPoints = pendingPoints
        self.queuedOperations = queuedOperations
        self.quarantinedOperations = quarantinedOperations
        self.quarantinedPoints = quarantinedPoints
        self.pendingDeletions = pendingDeletions
        self.lastUploadAt = lastUploadAt
        self.lastDeletionAcknowledgedAt = lastDeletionAcknowledgedAt
        self.quarantineReasons = quarantineReasons
        self.deletedAreaPoints = deletedAreaPoints
        self.quarantinedUndos = quarantinedUndos
        self.unprovedPoints = unprovedPoints
        self.unreachableSince = unreachableSince
    }
}

/// The phone's single FIFO of `batch` and `delete` operations (interface 8).
///
/// A batch operation (at most `Contract.maxOverlandFeatures` points) is formed from pending rows in
/// one transaction before its first attempt; its points leave pending state only when the hub
/// replied `{"result":"ok"}`. An operation is sent only after every earlier one was acknowledged or
/// quarantined. An unreachable hub stops the flush with backoff; nothing is dropped.
public protocol Outbox: Sendable {
    /// Forms batches and sends operations in order until the queue is empty or the hub is
    /// unreachable. Concurrent calls coalesce into one flush.
    func flush() async
    func status() async throws -> OutboxStatus
    /// Emits the current status, then every change.
    func statusUpdates() -> AsyncStream<OutboxStatus>
}
