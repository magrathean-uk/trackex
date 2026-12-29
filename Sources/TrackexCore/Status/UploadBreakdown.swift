import Foundation

/// The breakdown behind the Settings upload headline (#287): what the Apple Watch still has to hand over, what
/// waits in this iPhone's queue, what the hub refused and which deletions are pending. Each part is its own
/// figure; a nil input is unknown and is shown as unavailable, never as zero. Pure, so the rows are tested
/// without a view.
public struct UploadBreakdown: Equatable, Sendable {
    /// Groups of points the Watch has sent or sealed that this iPhone has not saved; nil when unreadable.
    public var watchBatchesWaiting: Int?
    /// The phone's queue counts; nil when the store could not be read.
    public var outbox: OutboxStatus?

    public init(watchBatchesWaiting: Int?, outbox: OutboxStatus?) {
        self.watchBatchesWaiting = watchBatchesWaiting
        self.outbox = outbox
    }

    /// Points waiting for the hub on this iPhone, without the ones the hub refused (those are still stored as
    /// pending, but they are held, not waiting).
    public var waitingPoints: Int? {
        outbox.map { max(0, $0.pendingPoints - $0.quarantinedPoints) }
    }

    /// Queued uploads that are not deletions.
    public var queuedUploads: Int? {
        outbox.map { max(0, $0.queuedOperations - $0.pendingDeletions) }
    }

    public var pendingDeletions: Int? { outbox?.pendingDeletions }

    public struct Row: Equatable, Sendable {
        public var title: String
        public var value: String
        public init(_ title: String, _ value: String) {
            self.title = title
            self.value = value
        }
    }

    /// "From Apple Watch": the wait between the Watch and this iPhone. It ends when this iPhone has saved the
    /// points, whatever the hub has done since.
    public var watchRow: Row {
        guard let count = watchBatchesWaiting else { return Row("From Apple Watch", "Unavailable") }
        switch count {
        case 0: return Row("From Apple Watch", "Nothing waiting")
        case 1: return Row("From Apple Watch", "1 group waiting")
        default: return Row("From Apple Watch", "\(count.formatted()) groups waiting")
        }
    }

    /// "On this iPhone": points and uploads waiting for the hub.
    public var phoneRow: Row {
        guard let points = waitingPoints, let uploads = queuedUploads else { return Row("On this iPhone", "Unavailable") }
        if points == 0, uploads == 0 { return Row("On this iPhone", "Nothing waiting") }
        let items = uploads == 1 ? "1 upload" : "\(uploads.formatted()) uploads"
        return Row("On this iPhone", "\(Self.points(points)), \(items)")
    }

    public var deletionRow: Row {
        guard let count = pendingDeletions else { return Row("Deletions waiting", "Unavailable") }
        return Row("Deletions waiting", count.formatted())
    }

    /// The rows of the main group, in order.
    public var rows: [Row] { [watchRow, phoneRow, deletionRow] }

    /// Why the headline says "Points waiting from the Watch" while the phone's queue is empty; nil otherwise.
    public var watchExplanation: String? {
        guard let batches = watchBatchesWaiting, batches > 0 else { return nil }
        // Empty only when the queue was read and holds nothing: no point, upload, deletion or held item.
        let phoneEmpty = outbox.map {
            $0.pendingPoints == 0 && $0.queuedOperations == 0 && $0.pendingDeletions == 0
                && $0.quarantinedPoints == 0 && $0.quarantinedOperations == 0
        }
        let lead = batches == 1
            ? "1 group of points from your Apple Watch has not reached this iPhone yet."
            : "\(batches.formatted()) groups of points from your Apple Watch have not reached this iPhone yet."
        switch phoneEmpty {
        case true?: return lead + " The queue on this iPhone is empty because it cannot send what it has not received."
        case false?: return lead + " They are sent on to the hub once this iPhone has saved them."
        case nil: return lead + " The queue on this iPhone could not be read."
        }
    }

    // MARK: Times

    /// The latest hub acknowledgement of any kind, shown only when a deletion made it newer than the last
    /// point upload. "Last upload" is the last acknowledgement of points and has a line of its own, so one never
    /// looks like the other.
    public var lastAcknowledgement: Date? {
        guard let acknowledged = outbox?.lastAcknowledgementAt, acknowledged != outbox?.lastUploadAt else { return nil }
        return acknowledged
    }

    // MARK: Words

    static func points(_ count: Int) -> String { count == 1 ? "1 point" : "\(count.formatted()) points" }

    /// The note while sends fail as unreachable. `hubIsLocal` is whether the hub's address is on a local
    /// network, nil when unknown; a VPN is only mentioned where it can be the cause.
    public static func unreachableNote(hubIsLocal: Bool?) -> String {
        if hubIsLocal == true {
            return "Cannot reach your hub. Check that it is on and that this iPhone is on the same network."
        }
        return "Cannot reach your hub. Check your connection. If your hub needs a VPN, check that it is on."
    }
}

extension OutboxStatus {
    /// Held points the hub refused. Points of a deleted area, and those the hub could not prove it may take, are
    /// held by this iPhone without being sent.
    public var refusedPoints: Int { max(0, quarantinedPoints - deletedAreaPoints - unprovedPoints) }

    /// Whether anything held is a refusal by the hub. An operation without points counts unless every reason
    /// names a hold that does not prove one.
    public var hasHubRefusal: Bool {
        if refusedPoints > 0 { return true }
        guard quarantinedOperations > 0 else { return false }
        if quarantineReasons.isEmpty { return quarantinedPoints == 0 }
        let local = [Self.deletedAreaCode, Self.unprovedInputCode, Self.historyChangedCode]
        return quarantineReasons.contains { !local.contains($0) }
    }

    /// History changed before a request could be verified; this iPhone may have held it without the hub replying.
    static let historyChangedCode = "history_recovery_changed"
}

/// One tap on Send Again: in progress, then exactly one result. Requeueing is not acceptance: only a queue
/// that is empty afterwards is reported as confirmed by the hub.
public enum SendAgainState: Equatable, Sendable {
    case idle
    case sending
    case finished(Result)

    public enum Result: Equatable, Sendable {
        /// Moved back to the queue, still waiting for the hub to answer.
        case queued(points: Int)
        /// The hub took everything after the retry.
        case accepted
        /// The hub refused some of them again; `points` is 0 when that was only an import undo.
        case refusedAgain(points: Int)
        /// This iPhone holds these points back again without sending them, so the hub refused nothing.
        case heldHere(points: Int)
        /// Nothing moved (nothing held, or sending is paused).
        case nothingMoved
        /// The retry could not run.
        case failed
    }

    public var isSending: Bool { self == .sending }

    /// The result of a retry from what it returned and the queue after it. `moved` is nil when it threw.
    public static func result(moved: Int?, after: OutboxStatus?) -> Result {
        guard let moved else { return .failed }
        guard moved > 0 else { return .nothingMoved }
        guard let after else { return .queued(points: 0) }
        // Locally held points are no new refusal, whatever else is held.
        // Every held import undo was sent again, so one held now was refused again and nothing reads as accepted.
        let refused = after.refusedPoints
        if refused > 0 || after.quarantinedUndos > 0 { return .refusedAgain(points: refused) }
        let waiting = max(0, after.pendingPoints - after.quarantinedPoints)
        if waiting > 0 || after.queuedOperations > 0 { return .queued(points: waiting) }
        return after.unprovedPoints > 0 ? .heldHere(points: after.unprovedPoints) : .accepted
    }

    public var message: String? {
        guard case let .finished(result) = self else { return self == .sending ? "Sending again\u{2026}" : nil }
        switch result {
        case .queued: return "Queued again. The hub has not confirmed them yet."
        case .accepted: return "The hub confirmed them."
        case .refusedAgain(points: 0): return "The hub did not accept an import undo. It stays on this iPhone."
        case let .refusedAgain(points):
            return "The hub refused \(UploadBreakdown.points(points)) again. They stay on this iPhone."
        case let .heldHere(points):
            return "This iPhone is still holding back \(UploadBreakdown.points(points)). The hub did not refuse them, but "
                + "it has not proved that it can accept them."
        case .nothingMoved: return "Nothing was sent again. Held day and area deletions are never sent again."
        case .failed: return "Could not send again. Try again in a moment."
        }
    }
}
