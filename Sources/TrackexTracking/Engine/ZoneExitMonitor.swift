import Foundation
import TrackexCore

/// A zone condition's state as the platform monitor reports it.
enum ZoneConditionState: Sendable, Hashable {
    case satisfied
    case unsatisfied
    case unknown
    /// The platform refused the condition: the app's monitoring budget is full
    /// (`CLMonitor.Event.conditionLimitExceeded`).
    case limitExceeded
}

/// Why a zone wait failed.
enum ZoneMonitorError: Error, Equatable {
    /// The platform could not monitor one of the wait's conditions.
    case conditionLimitExceeded
    /// The platform monitor's events ended while the process lives on; the next wait creates it again.
    case monitorEnded
}

/// One event of the platform monitor.
struct ZoneConditionEvent: Sendable, Hashable {
    var identifier: String
    var state: ZoneConditionState
}

/// The platform monitor behind `ZoneExitMonitor`: on iOS one named `CLMonitor`. Host tests pass a fake,
/// so the ownership logic below runs the same on the host and on the phone.
protocol ZoneMonitorBackend: Sendable {
    /// Creates the monitor, removes the conditions a previous process left behind and returns its events.
    func open() async -> AsyncStream<ZoneConditionEvent>
    /// Adds a circular condition, assumed satisfied.
    func add(_ circle: ZoneCircle, identifier: String) async
    func remove(_ identifier: String) async
    func close() async
}

extension ZoneMonitorBackend {
    func close() async {}
}

/// The zone monitor's waits (N22). One backend and one event reader at a time; each
/// `waitUntilOutside` call owns a token, its own uniquely named conditions, their states and its waiter.
/// A retired wait removes only the conditions it added (a late add is removed by its own identifier)
/// and resolves only its own continuation, so a new wait is never disturbed by an old one's cleanup.
///
/// A wait takes its token when it is called, before it awaits the monitor's creation; a wait already
/// cancelled when it reaches the actor throws at once and takes no token (N22 fix round 3). After the await
/// it re-validates: a wait cancelled meanwhile, or older than a wait that registered meanwhile, throws
/// `CancellationError` without touching any other wait. A wait retires only older tokens, so a cancelled
/// wait never displaces a live one.
///
/// One sleep at a time, within the platform's monitoring budget: a new wait first retires any older one,
/// and every retirement queues its removals at once. Registrations and removals run one at a time, in
/// the order they were queued, so a retired sleep's removals always run before the replacement's adds.
/// A wait parks at once and its adds run in the queue, so cancelling it never waits for the queue. A
/// condition the platform refuses (`limitExceeded`) fails the wait with
/// `ZoneMonitorError.conditionLimitExceeded`, leaving the significant-change fallback to wake the sleep.
///
/// Should the platform's events end while the process lives on, the live wait fails with
/// `ZoneMonitorError.monitorEnded` and the next one creates the monitor again.
///
/// Exit hysteresis (`ZoneExitHysteresis`): every zone reporting unsatisfied makes the exit tentative and
/// asks for one fix (`onTentativeExit`). The wait returns once the monitor has reported outside for the
/// dwell. Any zone reporting satisfied again cancels the tentative exit, and so does a fix clearly inside
/// a zone (`noteFixInside`); after a fix vetoed it, only a fresh satisfied-to-unsatisfied transition (or the
/// fallback's confirmed fix) can end the wait, so a monitor that keeps estimating outside while the phone
/// is inside does not wake the sleep again and again.
actor ZoneExitMonitor {
    private struct Wait {
        var states: [String: ZoneConditionState]
        var continuation: CheckedContinuation<Void, any Error>?
        var retired = false
        var failure: ZoneMonitorError?
        /// The tentative exit's number and its dwell, while one is pending.
        var pending: (number: Int, dwell: Task<Void, Never>)?
        /// A fix inside a zone cancelled the last tentative exit; cleared by the next satisfied report.
        var vetoed = false
        var confirmed = false

        var isOutside: Bool { states.values.allSatisfy { $0 == .unsatisfied } }
    }

    private let backend: any ZoneMonitorBackend
    private let dwell: @Sendable () async throws -> Void
    private let onTentativeExit: @Sendable () -> Void
    private var tentativeExits = 0
    private var opening: Task<Void, Never>?
    private var reader: Task<Void, Never>?
    private var stopped = false
    private var waits: [Int: Wait] = [:]
    private var owners: [String: Int] = [:]
    /// The identifiers each wait has added and not yet handed to its removal.
    private var added: [Int: Set<String>] = [:]
    private var tokens = 0
    private var registrations: Task<Void, Never>?

    /// `dwell` returns after `ZoneExitHysteresis.dwell` (tests pass a gate); `onTentativeExit` asks the
    /// platform for one fix, which reaches the wait's fallback.
    init(
        backend: any ZoneMonitorBackend,
        dwell: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: ZoneExitHysteresis.dwell) },
        onTentativeExit: @escaping @Sendable () -> Void = {}
    ) {
        self.backend = backend
        self.dwell = dwell
        self.onTentativeExit = onTentativeExit
    }

    /// A fix inside a zone: cancels every tentative exit, which then needs a fresh transition.
    func noteFixInside() {
        for token in waits.keys {
            guard var wait = waits[token], !wait.retired, let pending = wait.pending else { continue }
            pending.dwell.cancel()
            wait.pending = nil
            wait.vetoed = true
            waits[token] = wait
        }
    }

    /// An event the wait's fallback heard: only one that proves the phone is still inside `zones`
    /// (`ZoneExitHysteresis.cancelsExit`) cancels the tentative exit.
    func noteFallback(_ event: LocationEvent, in zones: [ZoneCircle], now: Date) {
        if ZoneExitHysteresis.cancelsExit(event, from: zones, now: now) { noteFixInside() }
    }

    /// Creates the monitor (and its event reader) unless it exists.
    func prepare() async {
        await open()
    }

    func stop() async {
        stopped = true
        for token in waits.keys { retire(token) }
        await settled()
        await opening?.value
        reader?.cancel()
        await reader?.value
        reader = nil
        await backend.close()
    }

    /// Adds one condition per zone, assumed satisfied, and returns once every one reports unsatisfied.
    /// Its conditions are removed when it returns or throws.
    func waitUntilOutside(_ zones: [ZoneCircle]) async throws {
        guard !zones.isEmpty else { return }
        // A wait cancelled before it reached the actor takes no token.
        try Task.checkCancellation()
        tokens += 1
        let token = tokens
        await open()
        // The await boundary: nothing is registered or retired for a wait cancelled meanwhile, or for one a
        // newer wait already replaced.
        guard !stopped, !Task.isCancelled, !waits.keys.contains(where: { $0 > token }) else { throw CancellationError() }
        // The events ended before this wait could register: nothing would ever report its exit.
        guard opening != nil else { throw ZoneMonitorError.monitorEnded }
        for older in waits.keys where older < token { retire(older) }
        let ids = zones.indices.map { "sleep\(token)-zone\($0)" }
        waits[token] = Wait(states: Dictionary(uniqueKeysWithValues: ids.map { ($0, .satisfied) }))
        for id in ids { owners[id] = token }
        let conditions = Array(zip(ids, zones))
        enqueue { [backend] in
            for (id, circle) in conditions {
                // Retired before this add ran: nothing more is added.
                guard await self.isLive(token) else { return }
                await backend.add(circle, identifier: id)
                // Recorded even if the wait retired meanwhile: its removal, queued after this, takes it.
                await self.noteAdded(id, token: token)
            }
        }
        let outcome: Result<Void, any Error>
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    self.park(continuation, token: token)
                }
            } onCancel: {
                Task { await self.retire(token) }
            }
            outcome = .success(())
        } catch {
            outcome = .failure(error)
        }
        retire(token)
        waits[token] = nil
        for id in ids where owners[id] == token { owners[id] = nil }
        try outcome.get()
    }

    /// The token-owned state, for tests.
    var activeWaits: Int { waits.count }

    private func isLive(_ token: Int) -> Bool { waits[token]?.retired == false }

    private func noteAdded(_ id: String, token: Int) {
        added[token, default: []].insert(id)
    }

    private func takeAdded(_ token: Int) -> Set<String> {
        defer { added[token] = nil }
        return added[token] ?? []
    }

    private func park(_ continuation: CheckedContinuation<Void, any Error>, token: Int) {
        guard let wait = waits[token], !wait.retired else {
            continuation.resume(throwing: waits[token]?.failure ?? CancellationError())
            return
        }
        if wait.confirmed {
            continuation.resume()
        } else {
            waits[token]?.continuation = continuation
        }
    }

    /// Retires a wait once: resolves its waiter (with `failure`, or as cancelled) and queues the removal of
    /// whatever it added, behind any add still in flight.
    private func retire(_ token: Int, failure: ZoneMonitorError? = nil) {
        guard var wait = waits[token], !wait.retired else { return }
        wait.retired = true
        wait.failure = failure
        wait.pending?.dwell.cancel()
        wait.pending = nil
        let continuation = wait.continuation
        wait.continuation = nil
        waits[token] = wait
        enqueue { [backend] in
            for id in await self.takeAdded(token).sorted() { await backend.remove(id) }
        }
        if let continuation { continuation.resume(throwing: failure ?? CancellationError()) }
    }

    /// Condition events the monitor has finished with, ignored ones included (for tests to wait on).
    private(set) var eventsHandled = 0

    private func handle(_ event: ZoneConditionEvent) {
        defer { eventsHandled += 1 }
        guard let token = owners[event.identifier], var wait = waits[token], !wait.retired else { return }
        switch event.state {
        case .unknown:
            return
        case .limitExceeded:
            retire(token, failure: .conditionLimitExceeded)
            return
        case .satisfied, .unsatisfied:
            break
        }
        wait.states[event.identifier] = event.state
        if event.state == .satisfied { wait.vetoed = false }
        if !wait.isOutside, let pending = wait.pending {
            // A re-entry inside the dwell: the exit never happened.
            pending.dwell.cancel()
            wait.pending = nil
        } else if wait.isOutside, wait.pending == nil, !wait.vetoed, !wait.confirmed {
            tentativeExits += 1
            let number = tentativeExits
            let dwell = dwell
            wait.pending = (number, Task {
                do { try await dwell() } catch { return }
                self.confirm(token, number: number)
            })
            onTentativeExit()
        }
        waits[token] = wait
    }

    /// The dwell of tentative exit `number` ended: the exit counts if it is still the pending one.
    private func confirm(_ token: Int, number: Int) {
        guard var wait = waits[token], !wait.retired, wait.pending?.number == number, wait.isOutside else { return }
        wait.pending = nil
        wait.confirmed = true
        let resumed = wait.continuation
        wait.continuation = nil
        waits[token] = wait
        resumed?.resume()
    }

    /// Runs `operation` after every registration or removal queued before it.
    private func enqueue(_ operation: @escaping @Sendable () async -> Void) {
        let previous = registrations
        registrations = Task {
            await previous?.value
            await operation()
        }
    }

    /// Returns once every queued registration and removal has run (for tests).
    func settled() async {
        while let tail = registrations {
            await tail.value
            if registrations == tail { break }
        }
    }

    private func open() async {
        guard !stopped else { return }
        if let opening {
            await opening.value
            return
        }
        let backend = backend
        let task = Task {
            let events = await backend.open()
            reader = Task { await self.read(events) }
        }
        opening = task
        await task.value
    }

    private func read(_ events: AsyncStream<ZoneConditionEvent>) async {
        for await event in events { handle(event) }
        guard !stopped else { return }
        // The sequence is meant to end only with the process. Fail the live wait, so the engine logs it and
        // resumes tracking, and let the next wait create the monitor again.
        opening = nil
        for token in waits.keys { retire(token, failure: .monitorEnded) }
    }
}

/// The two ways out of a zone sleep, raced (N22): the zone monitor's exit and the significant-change or
/// visit fallback fix. The first to return wins, and the other is cancelled without waiting for it, so a
/// fallback fix wakes the sleep even while the monitor's registration is still queued. A monitor the
/// platform's budget refused (`conditionLimitExceeded`) leaves the fallback alone to decide. Any other
/// failure ends the wait with that error. Cancelling the race cancels both and throws `CancellationError`.
enum ZoneExitRace {
    static func firstExit(
        monitor: @escaping @Sendable () async throws -> Void, fallback: @escaping @Sendable () async throws -> Void
    ) async throws {
        let (outcomes, report) = AsyncStream.makeStream(of: Result<Void, any Error>.self)
        let watching = Task {
            do {
                try await monitor()
                report.yield(.success(()))
            } catch ZoneMonitorError.conditionLimitExceeded {
                // The fallback alone decides.
            } catch {
                report.yield(.failure(error))
            }
        }
        let falling = Task {
            do {
                try await fallback()
                report.yield(.success(()))
            } catch {
                report.yield(.failure(error))
            }
        }
        let first: Result<Void, any Error>? = await withTaskCancellationHandler {
            var iterator = outcomes.makeAsyncIterator()
            return await iterator.next()
        } onCancel: {
            report.finish()
        }
        watching.cancel()
        falling.cancel()
        report.finish()
        guard let first else { throw CancellationError() }
        try first.get()
    }
}
