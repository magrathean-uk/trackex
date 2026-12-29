import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexTracking

/// Fakes for the N22 ordering tests: a commit gate, a zone-observer fake, a zone-monitor backend and a
/// virtual watchdog clock. Each exposes the acknowledgement the tests wait on before forcing an order.

/// A `RecordingPointSink` whose commits can be held: `hold(where:)` holds the first later commit whose
/// points match, until `release()`.
final class GatedPointSink: PointSink {
    let base: RecordingPointSink
    private struct Gate {
        var predicate: (@Sendable ([Point]) -> Bool)?
        var waiter: CheckedContinuation<Void, Never>?
        var heldCommits = 0
    }

    private let gate = Mutex(Gate())

    init(zones: [ZoneCircle] = []) { base = RecordingPointSink(zones: zones) }

    var points: [Point] { base.points }
    var stored: [Point] { base.stored }
    /// The commit-gate acknowledgement: a matching commit is waiting.
    var isHeld: Bool { gate.withLock { $0.waiter != nil } }
    var heldCommits: Int { gate.withLock { $0.heldCommits } }

    func hold(where predicate: @escaping @Sendable ([Point]) -> Bool) {
        gate.withLock { $0.predicate = predicate }
    }

    func release() {
        let waiter = gate.withLock { state -> CheckedContinuation<Void, Never>? in
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        let matches = gate.withLock { state -> Bool in
            guard let predicate = state.predicate, predicate(points) else { return false }
            state.predicate = nil
            state.heldCommits += 1
            return true
        }
        if matches {
            await withCheckedContinuation { continuation in
                gate.withLock { $0.waiter = continuation }
            }
        }
        return try await base.commit(points, origin: origin, endOfStream: endOfStream)
    }

    func ackedSeq(installID: UUID) async throws -> Int { 0 }
}

/// Delivers a pending zone list even after the observing task is cancelled.
final class ZoneFeed: Sendable {
    private struct State {
        var queue: [[Zone]] = []
        var waiter: CheckedContinuation<[Zone]?, Never>?
        var finished = false
    }

    private let state = Mutex(State())

    var isWaiting: Bool { state.withLock { $0.waiter != nil } }

    func next() async -> [Zone]? {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> [Zone]?? in
                if !state.queue.isEmpty { return .some(state.queue.removeFirst()) }
                if state.finished { return .some(nil) }
                state.waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    func send(_ list: [Zone]) {
        let waiter = state.withLock { state -> CheckedContinuation<[Zone]?, Never>? in
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            state.queue.append(list)
            return nil
        }
        waiter?.resume(returning: list)
    }

    func finish() {
        let waiter = state.withLock { state -> CheckedContinuation<[Zone]?, Never>? in
            state.finished = true
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(returning: nil)
    }
}

/// A zone store that can hold a subscription's first snapshot until the test releases it.
final class ScriptedZoneObserver: ZoneStoring {
    private struct State {
        var list: [Zone]
        var feeds: [ZoneFeed] = []
        var held: [(feed: ZoneFeed, list: [Zone])] = []
        var holdsInitial = false
        var zonesCalls = 0
    }

    private let state: Mutex<State>

    init(_ zones: [Zone]) { state = Mutex(State(list: zones)) }

    var zonesCalls: Int { state.withLock { $0.zonesCalls } }
    var subscriptions: Int { state.withLock { $0.feeds.count } }
    var isWaitingForHeldList: Bool { state.withLock { $0.held.contains { $0.feed.isWaiting } } }
    var list: [Zone] { state.withLock { $0.list } }

    func holdInitial(_ hold: Bool) { state.withLock { $0.holdsInitial = hold } }

    func zones() async throws -> [Zone] {
        state.withLock { state in
            state.zonesCalls += 1
            return state.list
        }
    }

    func save(_ zone: Zone) async throws {}
    func remove(id: UUID) async throws {}

    func updates() -> AsyncStream<[Zone]> {
        let feed = ZoneFeed()
        state.withLock { state in
            if state.holdsInitial {
                state.held.append((feed, state.list))
            } else {
                feed.send(state.list)
            }
            state.feeds.append(feed)
        }
        return AsyncStream(unfolding: { await feed.next() })
    }

    func releaseAndFinishHeld() {
        let held = state.withLock { state in
            defer { state.held = [] }
            return state.held
        }
        for entry in held {
            entry.feed.send(entry.list)
            entry.feed.finish()
        }
    }

    /// Delivers every held first list, however old by now, and then the current one.
    func releaseHeld() {
        let (held, list) = state.withLock { state in
            defer { state.held = [] }
            return (state.held, state.list)
        }
        for entry in held {
            entry.feed.send(entry.list)
            entry.feed.send(list)
        }
    }

    /// Changes the zones; every subscription not holding its first list receives the new list.
    func publish(_ list: [Zone]) {
        let feeds = state.withLock { state -> [ZoneFeed] in
            state.list = list
            return state.feeds.filter { feed in !state.held.contains { $0.feed === feed } }
        }
        for feed in feeds { feed.send(list) }
    }

    /// Ends every subscription, as a failed observation.
    func endAll() {
        for feed in state.withLock({ $0.feeds }) { feed.finish() }
    }
}

/// The platform zone monitor for `ZoneExitMonitor`, with gates on adds and removals by identifier prefix.
actor FakeZoneMonitorBackend: ZoneMonitorBackend {
    private(set) var added: [String] = []
    private(set) var removed: [String] = []
    private(set) var live: Set<String> = []
    private(set) var events: AsyncStream<ZoneConditionEvent>.Continuation?
    private var addGate: String?
    private var removeGate: String?
    private var heldAdds: [CheckedContinuation<Void, Never>] = []
    private var heldRemoves: [CheckedContinuation<Void, Never>] = []
    private(set) var opens = 0
    /// The platform's monitoring budget: an add beyond it is refused with a `limitExceeded` event.
    private var limit: Int?
    /// Identifiers refused because the budget was full.
    private(set) var exceeded: [String] = []

    init(limit: Int? = nil) { self.limit = limit }

    private var openGate = false
    private var heldOpen: CheckedContinuation<Void, Never>?

    /// Holds the next `open()` until `releaseOpen()`.
    func gateOpen() { openGate = true }
    var isOpenHeld: Bool { heldOpen != nil }

    func releaseOpen() {
        openGate = false
        heldOpen?.resume()
        heldOpen = nil
    }

    func open() async -> AsyncStream<ZoneConditionEvent> {
        opens += 1
        if openGate { await withCheckedContinuation { heldOpen = $0 } }
        let (stream, continuation) = AsyncStream.makeStream(of: ZoneConditionEvent.self)
        events = continuation
        return stream
    }

    func add(_ circle: ZoneCircle, identifier: String) async {
        if let addGate, identifier.hasPrefix(addGate) {
            await withCheckedContinuation { heldAdds.append($0) }
        }
        added.append(identifier)
        if let limit, live.count >= limit {
            exceeded.append(identifier)
            events?.yield(ZoneConditionEvent(identifier: identifier, state: .limitExceeded))
            return
        }
        live.insert(identifier)
    }

    func remove(_ identifier: String) async {
        if let removeGate, identifier.hasPrefix(removeGate) {
            await withCheckedContinuation { heldRemoves.append($0) }
        }
        removed.append(identifier)
        live.remove(identifier)
    }

    func gateAdds(_ prefix: String?) { addGate = prefix }
    func gateRemoves(_ prefix: String?) { removeGate = prefix }
    var heldAddCount: Int { heldAdds.count }
    var heldRemoveCount: Int { heldRemoves.count }

    func releaseAdds() {
        addGate = nil
        let held = heldAdds
        heldAdds = []
        for continuation in held { continuation.resume() }
    }

    func releaseRemoves() {
        removeGate = nil
        let held = heldRemoves
        heldRemoves = []
        for continuation in held { continuation.resume() }
    }

    func send(_ identifier: String, _ state: ZoneConditionState) {
        events?.yield(ZoneConditionEvent(identifier: identifier, state: state))
    }
}

/// A virtual clock for the watchdog: `wait` suspends until `advance` passes its deadline or the waiting
/// task is cancelled. `installed` is the timer-installation acknowledgement.
@MainActor
final class VirtualClock {
    private struct Timer {
        var id: Int
        var deadline: Date
        var continuation: CheckedContinuation<Void, any Error>
    }

    private(set) var now: Date
    private var timers: [Timer] = []
    private var cancelled: Set<Int> = []
    private var nextID = 0
    private(set) var installed = 0
    var pending: Int { timers.count }

    init(_ now: Date) { self.now = now }

    func wait(_ duration: Duration) async throws {
        nextID += 1
        let id = nextID
        let deadline = now.addingTimeInterval(TimeInterval(duration.components.seconds))
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if cancelled.remove(id) != nil || Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                timers.append(Timer(id: id, deadline: deadline, continuation: continuation))
                installed += 1
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    private func cancel(_ id: Int) {
        guard let index = timers.firstIndex(where: { $0.id == id }) else {
            cancelled.insert(id)
            return
        }
        timers.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    /// Moves time on and fires every timer now due, oldest deadline first.
    func advance(_ seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
        let due = timers.filter { $0.deadline <= now }.sorted { $0.deadline < $1.deadline }
        timers.removeAll { $0.deadline <= now }
        for timer in due { timer.continuation.resume() }
    }
}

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

/// A thread-safe flag a task sets when it gets somewhere.
final class Flag: Sendable {
    private let state = Mutex(false)
    var isSet: Bool { state.withLock { $0 } }
    func set() { state.withLock { $0 = true } }
}

/// Yields until `condition` holds; records an issue after many rounds.
@MainActor
func settle(_ what: String = "condition", _ condition: () async -> Bool) async {
    // Bounded by time, not by a yield count: under a loaded host (the full gate runs suites in parallel)
    // other executors can need wall time before the condition holds.
    let deadline = ContinuousClock.now + .seconds(10)
    var rounds = 0
    while ContinuousClock.now < deadline {
        if await condition() { return }
        rounds += 1
        if rounds < 20_000 { await Task.yield() } else { try? await Task.sleep(for: .milliseconds(1)) }
    }
    Issue.record("never settled: \(what)")
}

/// Lets every ready task run for a while (for asserting that nothing happens).
@MainActor
func drainTasks(_ rounds: Int = 300) async {
    for _ in 0..<rounds { await Task.yield() }
}
