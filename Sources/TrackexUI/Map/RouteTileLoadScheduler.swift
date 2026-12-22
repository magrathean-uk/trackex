import Foundation
import Synchronization
import TrackexCore

/// Debounced, cancellable tile loading for the route tile renderer (M3, after Tesatlas's two fetch lanes).
///
/// MapKit draws a map tile at a time from several threads; each draw hands over the keys it misses. They are
/// gathered for `interactiveDelay` and loaded as one batch (the interactive lane). After a batch, the warm lane
/// waits `warmDelay` and prefetches one zoom level each way of the keys drawn at the current zoom: their parents
/// and their children not in memory, at most `maxPrefetch`, through the same store queue and its limits.
/// A camera move to another data zoom (`cameraMoved`, from the map view) starts a new epoch: the warm lane of the
/// old one is cancelled, and pending keys and running batches more than one level from the new zoom are dropped
/// and cancelled (the store finishes downloads already running and drops the rest of their queue,
/// `RouteTileStore.run`). Keys are judged by their zoom, not by when they were asked for, so a tile drawn at
/// the new zoom while the gesture ran is never dropped. `stop` cancels everything when the map goes away.
final class RouteTileLoadScheduler: Sendable {
    static let interactiveDelay: Duration = .milliseconds(10)
    static let warmDelay: Duration = .milliseconds(50)
    /// Most keys one warm prefetch asks for; the store's queue limit bounds what is kept.
    static let maxPrefetch = 64
    /// Most drawn keys remembered for the warm lane (#301). The newest are kept, so after a long pan at one zoom
    /// the candidates are the places last on screen, not every place passed; storage, the sort and the cache
    /// probes are bounded by this whatever the distance travelled. A view holds at most `maxTilesPerDraw` keys, so
    /// this is a few screens.
    static let maxDrawn = 192
    /// Most keys waiting for the next batch; the oldest go first, as a pan outruns the store.
    static let maxPending = 512

    typealias Load = @Sendable ([RouteTileKey]) async -> Void

    private enum RunningKind {
        /// Waiting for the batch to gather: never cancelled by a camera move (its keys are filtered).
        case gathering
        /// Loading keys of these zooms.
        case batch(Set<Int32>)
        case warm
    }

    private struct Running {
        var task: Task<Void, Never>
        var kind: RunningKind
    }

    private struct Batch {
        var keys: [RouteTileKey]
        var load: Load
        var epoch: Int
    }

    private struct State {
        var epoch = 0
        /// The camera's data zoom; nil before the map reports one.
        var zoom: Int32?
        var pending: [RouteTileKey] = []
        var pendingSet: Set<RouteTileKey> = []
        /// Keys drawn at `zoom` in this epoch, for the warm lane.
        var drawn = RecentKeys(capacity: RouteTileLoadScheduler.maxDrawn)
        var load: Load?
        var flushScheduled = false
        var warmScheduled = false
        var tasks: [Int: Running] = [:]
        var nextTask = 0
        var stopped = false
        var stats = Stats()
    }

    /// What the scheduler held and spent, for the bench and tests (#301).
    struct Stats: Equatable {
        /// Most warm candidates held at once.
        var candidateHighWater = 0
        /// Longest time the lock was held by a warm decision or a request, nanoseconds.
        var longestLockNanos: UInt64 = 0
        /// Keys the warm lane asked for, in total.
        var prefetched = 0
        /// Warm passes dropped because the camera had moved on.
        var obsoleteWarm = 0
    }

    /// The newest `capacity` keys, each once; the oldest go first. Eviction scans at most `capacity` entries.
    struct RecentKeys: Sendable {
        let capacity: Int
        private var seen: [RouteTileKey: Int] = [:]
        private var next = 0

        init(capacity: Int) { self.capacity = capacity }

        var count: Int { seen.count }
        /// Oldest first.
        var keys: [RouteTileKey] { seen.sorted { $0.value < $1.value }.map(\.key) }

        mutating func insert(_ key: RouteTileKey) {
            seen[key] = next
            next += 1
            if seen.count > capacity, let oldest = seen.min(by: { $0.value < $1.value })?.key { seen[oldest] = nil }
        }

        mutating func formUnion(_ other: [RouteTileKey]) { other.forEach { insert($0) } }

        mutating func retain(_ keep: (RouteTileKey) -> Bool) { seen = seen.filter { keep($0.key) } }
    }

    private let state = Mutex(State())
    private let cached: @Sendable (RouteTileKey) -> RouteTile?
    private let sleep: @Sendable (Duration) async throws -> Void

    init(
        cached: @escaping @Sendable (RouteTileKey) -> RouteTile?,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.cached = cached
        self.sleep = sleep
    }

    /// The current epoch (moves with the data zoom), for tests.
    var epoch: Int { state.withLock { $0.epoch } }

    /// The camera settled at data zoom `zoom`: a new epoch when it changed (see the type's note).
    func cameraMoved(toZoom zoom: Int32) {
        let cancelled: [Task<Void, Never>] = state.withLock { state in
            guard !state.stopped, state.zoom != zoom else { return [] }
            state.epoch += 1
            state.zoom = zoom
            let near = { (z: Int32) in abs(z - zoom) <= 1 }
            state.pending = state.pending.filter { near($0.z) }
            state.pendingSet = Set(state.pending)
            state.drawn.retain { $0.z == zoom }
            state.warmScheduled = false
            var cancelled: [Task<Void, Never>] = []
            for (id, running) in state.tasks {
                switch running.kind {
                case .gathering: continue
                case let .batch(zooms) where zooms.contains(where: near): continue
                case .batch, .warm:
                    cancelled.append(running.task)
                    state.tasks[id] = nil
                }
            }
            return cancelled
        }
        cancelled.forEach { $0.cancel() }
    }

    /// Queues `keys` (missing or due) and remembers `drawn` (at the camera's zoom) for the warm lane; `load`
    /// runs each batch.
    func request(_ keys: [RouteTileKey], drawn: [RouteTileKey], load: @escaping Load) {
        state.withLock { state in
            guard !state.stopped else { return }
            state.load = load
            let started = ContinuousClock.now
            state.drawn.formUnion(drawn.filter { key in state.zoom.map { $0 == key.z } ?? true })
            state.stats.candidateHighWater = max(state.stats.candidateHighWater, state.drawn.count)
            for key in keys where state.pendingSet.insert(key).inserted { state.pending.append(key) }
            if state.pending.count > Self.maxPending {
                state.pending.removeFirst(state.pending.count - Self.maxPending)
                state.pendingSet = Set(state.pending)
            }
            defer { Self.noteLock(&state, since: started) }
            if !state.pending.isEmpty, !state.flushScheduled {
                state.flushScheduled = true
                spawn(&state, kind: .gathering, priority: .userInitiated) { scheduler, id in await scheduler.flush(task: id) }
            }
        }
    }

    /// Cancels every pending and running load; later requests are ignored.
    func stop() {
        let tasks = state.withLock { state in
            state.stopped = true
            state.pending = []
            state.pendingSet = []
            state.load = nil
            defer { state.tasks = [:] }
            return state.tasks.values.map(\.task)
        }
        tasks.forEach { $0.cancel() }
    }

    private func spawn(
        _ state: inout State, kind: RunningKind, priority: TaskPriority,
        _ body: @escaping @Sendable (RouteTileLoadScheduler, Int) async -> Void
    ) {
        let id = state.nextTask
        state.nextTask += 1
        let task = Task.detached(priority: priority) { [self] in
            await body(self, id)
            self.state.withLock { _ = $0.tasks.removeValue(forKey: id) }
        }
        state.tasks[id] = Running(task: task, kind: kind)
    }

    /// Waits `interactiveDelay`, then loads what was gathered meanwhile as one batch.
    private func flush(task id: Int) async {
        do { try await sleep(Self.interactiveDelay) } catch { return }
        let batch: Batch? = state.withLock { state in
            state.flushScheduled = false
            guard !state.stopped, let load = state.load, !state.pending.isEmpty else { return nil }
            defer {
                state.pending = []
                state.pendingSet = []
            }
            // From here the batch is judged by its keys' zooms on a camera move.
            state.tasks[id]?.kind = .batch(Set(state.pending.map(\.z)))
            return Batch(keys: state.pending, load: load, epoch: state.epoch)
        }
        guard let batch, !Task.isCancelled else { return }
        let epoch = batch.epoch
        await batch.load(batch.keys)
        state.withLock { state in
            guard state.epoch == epoch, !state.stopped, !state.warmScheduled else { return }
            state.warmScheduled = true
            spawn(&state, kind: .warm, priority: .utility) { scheduler, _ in await scheduler.warm(epoch: epoch) }
        }
    }

    private static func noteLock(_ state: inout State, since started: ContinuousClock.Instant) {
        let elapsed = started.duration(to: .now).components
        let nanos = UInt64(max(0, elapsed.seconds)) * 1_000_000_000 + UInt64(max(0, elapsed.attoseconds / 1_000_000_000))
        state.stats.longestLockNanos = max(state.stats.longestLockNanos, nanos)
    }

    /// What the scheduler has held and spent so far, for tests and the bench.
    var stats: Stats { state.withLock { $0.stats } }

    /// The warm pass: only a snapshot of at most `maxDrawn` keys is taken under the lock; the sort and the cache
    /// probes run outside it, and the result is dropped when the camera moved meanwhile (#301).
    private func warm(epoch: Int) async {
        do { try await sleep(Self.warmDelay) } catch { return }
        let snapshot: ([RouteTileKey], Load)? = state.withLock { state in
            let started = ContinuousClock.now
            defer { Self.noteLock(&state, since: started) }
            guard state.epoch == epoch, !state.stopped, let load = state.load else { return nil }
            state.warmScheduled = false
            return (state.drawn.keys, load)
        }
        guard let (drawn, load) = snapshot, !Task.isCancelled else { return }
        let keys = Self.prefetch(around: Set(drawn), cached: cached)
        let current = state.withLock { state -> Bool in
            let current = state.epoch == epoch && !state.stopped
            if current { state.stats.prefetched += keys.count } else { state.stats.obsoleteWarm += 1 }
            return current
        }
        guard current, !keys.isEmpty, !Task.isCancelled else { return }
        await load(keys)
    }

    /// One zoom level each way of `drawn`: parents first (few, and the stand-in on a zoom out), then children,
    /// each once, none in memory, at most `maxPrefetch`.
    static func prefetch(around drawn: Set<RouteTileKey>, cached: (RouteTileKey) -> RouteTile?) -> [RouteTileKey] {
        let sorted = drawn.sorted()
        var seen = drawn
        var result: [RouteTileKey] = []
        func add(_ key: RouteTileKey) -> Bool {
            guard result.count < maxPrefetch else { return false }
            if cached(key) == nil, seen.insert(key).inserted { result.append(key) }
            return true
        }
        for key in sorted { if let parent = key.ancestor(levels: 1), !add(parent) { return result } }
        for key in sorted { for child in key.children where !add(child) { return result } }
        return result
    }
}
