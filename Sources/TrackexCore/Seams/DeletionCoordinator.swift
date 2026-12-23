public enum DeletionTarget: Sendable, Hashable {
    case day(LocalDay)
    case area(ZoneCircle)
}

public struct DeletionID: Sendable, Hashable, Codable {
    public var rawValue: Int64

    public init(rawValue: Int64) {
        self.rawValue = rawValue
    }
}

public struct DeletionTicket: Sendable, Hashable {
    public var id: DeletionID
    public var target: DeletionTarget
    /// Points removed from the phone store.
    public var localDeleted: Int

    public init(id: DeletionID, target: DeletionTarget, localDeleted: Int) {
        self.id = id
        self.target = target
        self.localDeleted = localDeleted
    }
}

public enum DeletionState: Sendable, Hashable {
    /// Done on the phone; the hub has not replied `{"deleted": n}` yet.
    case pending(localDeleted: Int)
    /// The hub replied `{"deleted": hubDeleted}`.
    case confirmed(localDeleted: Int, hubDeleted: Int)
    /// The hub refused the operation; it stays in the store, counted in Settings.
    case quarantined(localDeleted: Int, errorCode: String)
}

/// Deletion by day or area on the phone and the hub (interface 8).
///
/// `delete` removes the matching points and their rows from batches not yet sent, and records a
/// permanent tombstone (day key or circle, `deleted_at`), in one transaction; it lets a batch in
/// flight finish, then enqueues the hub delete behind it. The UI reports completion only on
/// `.confirmed`; then the affected history cache entries are refetched.
public protocol DeletionCoordinator: Sendable {
    func delete(_ target: DeletionTarget) async throws -> DeletionTicket
    func state(of id: DeletionID) async throws -> DeletionState
    /// Emits the current state, then every change, finishing after `.confirmed` or `.quarantined`.
    func updates(for id: DeletionID) -> AsyncStream<DeletionState>
    /// Queued and in-flight deletions, oldest first.
    func pending() async throws -> [DeletionTicket]
    /// The day deletions the hub refused and nothing has replaced since, oldest first, one for each day. The day is
    /// gone from this phone and still on the hub. Such a deletion is never sent again by itself; `delete` with a new
    /// confirmation from the owner makes a new one, and the hub's answer to that settles both.
    func refusedDays() async throws -> [DeletionTicket]
}

extension DeletionCoordinator {
    public func refusedDays() async throws -> [DeletionTicket] { [] }
}
