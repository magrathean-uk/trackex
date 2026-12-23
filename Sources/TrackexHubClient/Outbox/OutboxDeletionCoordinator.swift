import Foundation
import Synchronization
import TrackexCore
import TrackexStore

/// The `DeletionCoordinator` over the phone store and `StoreOutbox` (interface 8).
///
/// `delete` runs the store's local deletion (points, markers and their rows in batches not yet sent
/// removed, permanent tombstone, hub delete appended to the FIFO behind every earlier operation, all
/// in one transaction), then asks the outbox to flush. A batch already in flight finishes first: the
/// outbox sends operations strictly in order. The state stays `.pending` until the hub replied
/// `{"deleted": n}`; a refusal is `.quarantined`. An unreachable hub or a hub error leaves it pending.
public struct OutboxDeletionCoordinator: DeletionCoordinator {
    private let store: PhoneStore
    private let outbox: StoreOutbox
    private let flushOnDelete: Bool

    /// - Parameter flushOnDelete: start a flush after each local deletion (the app's behaviour);
    ///   tests that drive the flush themselves pass false.
    public init(store: PhoneStore, outbox: StoreOutbox, flushOnDelete: Bool = true) {
        self.store = store
        self.outbox = outbox
        self.flushOnDelete = flushOnDelete
    }

    public func delete(_ target: DeletionTarget) async throws -> DeletionTicket {
        let ticket: DeletionTicket
        do {
            let admission = await outbox.deletionAdmission()
            let store = store
            let committed = CommittedTicket()
            // An area full of points takes a while, and a suspension that ends the app would roll all of it back.
            try await outbox.runWithBackgroundTime {
                let ticket: DeletionTicket
                switch admission {
                case .legacy, .provisional:
                    ticket = try await store.deleteLocally(target)
                case .managed(let position):
                    let binding = HubRecoveryMutation(position: position, operationID: UUID().uuidString)
                    ticket = try await store.deleteLocally(target, recovery: binding)
                case .held:
                    ticket = try await store.deleteLocally(target, holdForRecovery: true)
                }
                committed.value.withLock { $0 = ticket }
            }
            guard let stored = committed.value.withLock({ $0 }) else { throw CancellationError() }
            ticket = stored
        } catch {
            outbox.recordDeletion("deletion_failed", target: target, error: error)
            throw error
        }
        outbox.recordDeletion("deletion_queued", target: target, ticket: ticket)
        outbox.storeChanged()
        if flushOnDelete {
            let outbox = outbox
            Task { await outbox.flush() }
        }
        return ticket
    }

    public func state(of id: DeletionID) async throws -> DeletionState {
        guard let operation = try await store.operation(id.rawValue), case .delete = operation.kind else {
            throw StoreError.operationNotAvailable(id.rawValue)
        }
        return Self.state(operation)
    }

    public func updates(for id: DeletionID) -> AsyncStream<DeletionState> {
        let ticks = outbox.changes()
        let coordinator = self
        return AsyncStream { continuation in
            let task = Task {
                var last: DeletionState?
                for await _ in ticks {
                    let current: DeletionState
                    do {
                        current = try await coordinator.state(of: id)
                    } catch StoreError.operationNotAvailable {
                        break
                    } catch {
                        continue // A transient read error skips this tick; the next change reads again.
                    }
                    if current != last {
                        last = current
                        continuation.yield(current)
                    }
                    if case .pending = current { continue }
                    break
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func pending() async throws -> [DeletionTicket] {
        try await store.pendingDeletes().compactMap { operation in
            guard case .delete(let target) = operation.kind else { return nil }
            return DeletionTicket(
                id: DeletionID(rawValue: operation.id), target: target, localDeleted: operation.localDeleted ?? 0)
        }
    }

    public func refusedDays() async throws -> [DeletionTicket] {
        var refused: [LocalDay: DeletionTicket] = [:]
        // In the order they were made, so a day's latest deletion decides.
        for operation in try await store.operations().sorted(by: { $0.id < $1.id }) {
            guard case .delete(.day(let day)) = operation.kind else { continue }
            refused[day] = operation.state == .quarantined
                ? DeletionTicket(id: DeletionID(rawValue: operation.id), target: .day(day),
                                 localDeleted: operation.localDeleted ?? 0)
                : nil
        }
        return refused.values.sorted { $0.id.rawValue < $1.id.rawValue }
    }

    static func state(_ operation: OutboxOperation) -> DeletionState {
        let local = operation.localDeleted ?? 0
        switch operation.state {
        case .acknowledged: return .confirmed(localDeleted: local, hubDeleted: operation.hubDeleted ?? 0)
        case .quarantined: return .quarantined(localDeleted: local, errorCode: operation.errorCode ?? "")
        case .queued, .inFlight: return .pending(localDeleted: local)
        }
    }
}

/// Carries the ticket out of the background-time body, which returns nothing.
private final class CommittedTicket: Sendable {
    let value = Mutex<DeletionTicket?>(nil)
}

/// A `PointSink` that starts an outbox flush after every commit that stored points (the "flush on
/// new points" trigger). Everything else is the wrapped sink's.
///
/// While `gathers` holds, the phone's own points go out together instead (`PointGathering`), since each upload opens
/// a connection. They are already stored, so only the hub's view lags. What ends a movement is not held: an arrival or
/// a stop (`endOfStream`) and the entry into a zone, after which the process may be suspended. Watch points go at once.
public struct FlushingPointSink: PointSink {
    private let base: any PointSink
    private let outbox: StoreOutbox
    private let gathers: @Sendable () async -> Bool
    private let gathering: PointGathering

    /// - Parameter gathers: true while the phone's points may wait to be sent together: the app is in the background
    ///   and a recording keeps the process running. Asked at each commit; the default never waits. The app's flush on
    ///   coming to the front sends what waits then.
    public init(base: any PointSink, outbox: StoreOutbox, gathers: @escaping @Sendable () async -> Bool = { false }) {
        self.init(base: base, outbox: outbox, gathers: gathers, sleep: { try await Task.sleep(for: $0) })
    }

    init(
        base: any PointSink, outbox: StoreOutbox, gathers: @escaping @Sendable () async -> Bool,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.base = base
        self.outbox = outbox
        self.gathers = gathers
        gathering = PointGathering(sleep: sleep) { await outbox.flush(trigger: .newPoints) }
    }

    public func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        let receipt = try await base.commit(points, origin: origin, endOfStream: endOfStream)
        let changed = receipt.stored > 0 || receipt.queuedGapCarrier
        if changed { outbox.storeChanged() }
        // Counted before the task starts, so the commit that ends a recording finds every point before it.
        gathering.add(changed ? max(1, receipt.stored) : 0)
        let atOnce = origin != .phone || endOfStream || receipt.droppedInZone > 0
        guard changed || atOnce else { return receipt }
        let gathers = gathers, gathering = gathering
        Task {
            let waits = atOnce ? false : await gathers()
            gathering.settle(waits: waits)
        }
        return receipt
    }

    public func ackedSeq(installID: UUID) async throws -> Int {
        try await base.ackedSeq(installID: installID)
    }

    public func raiseFloor(installID: UUID, ackedThrough: Int) async throws -> PointSinkReceipt {
        let receipt = try await base.raiseFloor(installID: installID, ackedThrough: ackedThrough)
        if receipt.stored > 0 || receipt.queuedGapCarrier {
            outbox.storeChanged()
            let outbox = outbox
            Task { await outbox.flush(trigger: .newPoints) }
        }
        return receipt
    }
}
