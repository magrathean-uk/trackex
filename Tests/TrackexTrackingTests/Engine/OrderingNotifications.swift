import Foundation
import Synchronization
@testable import TrackexTracking

/// A notification centre whose `schedule` can be held, to land a recorded point mid-scheduling.
final class GatedWatchdogCentre: WatchdogNotificationCentre {
    let base: FakeWatchdogCentre
    private struct Gate {
        var holding = false
        var afterAdd = false
        var waiter: CheckedContinuation<Void, Never>?
    }

    private let gate = Mutex(Gate())
    init(clock: VirtualClock? = nil) { base = FakeWatchdogCentre(clock: clock) }
    @MainActor var delivered: [WatchdogNotification] { base.delivered }
    var isHeld: Bool { gate.withLock { $0.waiter != nil } }
    var isHolding: Bool { gate.withLock { $0.holding || $0.waiter != nil } }
    /// Holds the next scheduling before its add.
    func holdSchedules() { gate.withLock { $0.holding = true; $0.afterAdd = false } }
    /// Holds the next scheduling after its add has landed (the completion is late).
    func holdAfterAdd() { gate.withLock { $0.holding = true; $0.afterAdd = true } }
    /// Later schedulings pass; the one already held stays held until `release`.
    func stopHolding() { gate.withLock { $0.holding = false } }

    func release() {
        let waiter = gate.withLock { state -> CheckedContinuation<Void, Never>? in
            state.holding = false
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }

    private func hold(afterAdd: Bool) async {
        let hold = gate.withLock { $0.holding && $0.afterAdd == afterAdd }
        if hold {
            await withCheckedContinuation { continuation in gate.withLock { $0.waiter = continuation } }
        }
    }

    func schedule(_ notification: WatchdogNotification) async {
        await hold(afterAdd: false)
        await base.schedule(notification)
        await hold(afterAdd: true)
    }

    func scheduleReporting(_ notification: WatchdogNotification) async -> WatchdogScheduleResult {
        await scheduleReporting(notification, stillWanted: { true })
    }

    func scheduleReporting(
        _ notification: WatchdogNotification, stillWanted: @escaping @Sendable () async -> Bool
    ) async -> WatchdogScheduleResult {
        await hold(afterAdd: false)
        guard await stillWanted() else { return .withdrawn }
        let result = await base.scheduleReporting(notification)
        await hold(afterAdd: true)
        return result
    }

    func remove(identifiers: [String]) async { await base.remove(identifiers: identifiers) }
}
