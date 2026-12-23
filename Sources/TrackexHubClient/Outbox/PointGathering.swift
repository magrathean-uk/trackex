import Synchronization

/// Gathers new points while the app is in the background, so that they share an upload: at most one flush in each
/// `window`, sooner once `enough` points wait. The first point after a quiet window is sent at once. A window that is
/// cut short by a suspension ends when the process runs again; the points are in the store either way.
final class PointGathering: Sendable {
    /// A drive stores a point every 5 s and a walk about one every 18 s, so a window holds up to twelve.
    static let window: Duration = .seconds(60)
    /// Reached only when points come in faster than a recording makes them, such as commits replayed after a launch.
    static let enough = 20

    private struct State {
        var waiting = 0
        /// The running window; nil when the next point may go at once.
        var timer: Task<Void, Never>?
        /// Which window is current: a timer that wakes after a newer one replaced it does nothing.
        var window: UInt64 = 0
    }

    private let state = Mutex(State())
    private let sleep: @Sendable (Duration) async throws -> Void
    private let flush: @Sendable () async -> Void

    init(
        sleep: @escaping @Sendable (Duration) async throws -> Void, flush: @escaping @Sendable () async -> Void
    ) {
        self.sleep = sleep
        self.flush = flush
    }

    /// Counts points a commit stored; `settle` then decides whether they go.
    func add(_ count: Int) {
        state.withLock { $0.waiting += count }
    }

    /// Sends what waits, unless it may wait for the end of the running window.
    func settle(waits: Bool) {
        let due = state.withLock { state -> Bool in
            guard state.waiting > 0 else { return false }
            guard !waits || state.timer == nil || state.waiting >= Self.enough else { return false }
            startWindow(&state)
            return true
        }
        if due { send() }
    }

    private func windowEnded(_ window: UInt64) {
        let due = state.withLock { state -> Bool in
            guard state.window == window else { return false }
            state.timer = nil
            guard state.waiting > 0 else { return false }
            startWindow(&state)
            return true
        }
        if due { send() }
    }

    /// Takes what waits and starts a new window from now.
    private func startWindow(_ state: inout State) {
        state.waiting = 0
        state.window &+= 1
        state.timer?.cancel()
        let window = state.window, sleep = sleep
        state.timer = Task { [weak self] in
            do { try await sleep(Self.window) } catch { return }
            self?.windowEnded(window)
        }
    }

    private func send() {
        let flush = flush
        Task { await flush() }
    }
}
