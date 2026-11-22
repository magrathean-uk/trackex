import Foundation
import TrackexCore

/// A zone condition's state as the platform monitor reports it.
enum ZoneConditionState: Sendable, Hashable {
    case satisfied
    case unsatisfied
    case unknown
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
}

/// The zone monitor's waits (N22). One backend and one event reader for the life of the process; each
/// `waitUntilOutside` call owns a token, its own uniquely named conditions, their states and its waiter.
/// A retired wait removes only the conditions it added (a late add is removed by its own identifier)
/// and resolves only its own continuation, so a new wait is never disturbed by an old one's cleanup.
/// Registrations and removals run one at a time, in the order they were asked for, so the app never
/// holds an old and a new sleep's conditions at once beyond the order they were requested in.
actor ZoneExitMonitor {
    private struct Wait {
        var states: [String: ZoneConditionState]
        var added: Set<String> = []
        var continuation: CheckedContinuation<Void, any Error>?
        var retired = false

        var isOutside: Bool { states.values.allSatisfy { $0 == .unsatisfied } }
    }

    private let backend: any ZoneMonitorBackend
    private var opening: Task<Void, Never>?
    private var waits: [Int: Wait] = [:]
    private var owners: [String: Int] = [:]
    private var tokens = 0
    private var registrations: Task<Void, Never>?

    init(backend: any ZoneMonitorBackend) {
        self.backend = backend
    }

    /// Creates the monitor (and its event reader) unless it exists.
    func prepare() async {
        await open()
    }

    /// Adds one condition per zone, assumed satisfied, and returns once every one reports unsatisfied.
    /// Its conditions are removed when it returns or throws.
    func waitUntilOutside(_ zones: [ZoneCircle]) async throws {
        guard !zones.isEmpty else { return }
        tokens += 1
        let token = tokens
        let ids = zones.indices.map { "sleep\(token)-zone\($0)" }
        waits[token] = Wait(states: Dictionary(uniqueKeysWithValues: ids.map { ($0, .satisfied) }))
        for id in ids { owners[id] = token }
        let outcome: Result<Void, any Error>
        do {
            try await withTaskCancellationHandler {
                try await register(zip(ids, zones).map { ($0, $1) }, token: token)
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
        let added = waits[token]?.added ?? []
        waits[token] = nil
        for id in ids { owners[id] = nil }
        // Queued behind any registration already asked for, but not awaited: the engine reopens live
        // updates while the removal proceeds.
        for id in ids where added.contains(id) {
            enqueue { [backend] in await backend.remove(id) }
        }
        try outcome.get()
    }

    /// The token-owned state, for tests.
    var activeWaits: Int { waits.count }

    private func register(_ conditions: [(String, ZoneCircle)], token: Int) async throws {
        await open()
        for (id, circle) in conditions {
            guard waits[token]?.retired == false else { throw CancellationError() }
            await enqueue { [backend] in await backend.add(circle, identifier: id) }.value
            waits[token]?.added.insert(id)
            // Retired while the add was in flight: the cleanup removes the late condition by its identifier.
            guard waits[token]?.retired == false else { throw CancellationError() }
        }
    }

    private func park(_ continuation: CheckedContinuation<Void, any Error>, token: Int) {
        guard let wait = waits[token], !wait.retired else {
            continuation.resume(throwing: CancellationError())
            return
        }
        if wait.isOutside {
            continuation.resume()
        } else {
            waits[token]?.continuation = continuation
        }
    }

    private func retire(_ token: Int) {
        guard var wait = waits[token] else { return }
        wait.retired = true
        let continuation = wait.continuation
        wait.continuation = nil
        waits[token] = wait
        continuation?.resume(throwing: CancellationError())
    }

    private func handle(_ event: ZoneConditionEvent) {
        guard event.state != .unknown, let token = owners[event.identifier], var wait = waits[token],
              !wait.retired else { return }
        wait.states[event.identifier] = event.state
        var resumed: CheckedContinuation<Void, any Error>?
        if wait.isOutside {
            resumed = wait.continuation
            wait.continuation = nil
        }
        waits[token] = wait
        resumed?.resume()
    }

    /// Runs `operation` after every registration or removal asked for before it.
    @discardableResult
    private func enqueue(_ operation: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let previous = registrations
        let task = Task {
            await previous?.value
            await operation()
        }
        registrations = task
        return task
    }

    /// Returns once every queued registration and removal has run (for tests).
    func settled() async {
        while let tail = registrations {
            await tail.value
            if registrations == tail { break }
        }
    }

    private func open() async {
        if let opening {
            await opening.value
            return
        }
        let backend = backend
        let task = Task {
            let events = await backend.open()
            Task { await self.read(events) }
        }
        opening = task
        await task.value
    }

    private func read(_ events: AsyncStream<ZoneConditionEvent>) async {
        // The sequence ends only with the process; a failure leaves the significant-change backstop.
        for await event in events { handle(event) }
    }
}
