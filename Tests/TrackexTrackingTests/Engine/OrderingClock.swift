import Foundation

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
