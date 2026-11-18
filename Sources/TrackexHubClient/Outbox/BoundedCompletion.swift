import Foundation

/// The system's completion handler for a background-session wake, called at most once: when the wake's
/// work is done (`call()`), or at the latest `limit` after it was made, whichever comes first. However long
/// a settlement or the send after it takes, the system is not kept waiting; work still unsettled stays
/// pending in the store for the next wake.
public final class BoundedCompletion: @unchecked Sendable {
    /// About how long one wake may hold the system's completion handler.
    public static let defaultLimit: Duration = .seconds(20)

    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?
    private var timer: Task<Void, Never>?

    /// Starts the limit now.
    public init(
        limit: Duration = BoundedCompletion.defaultLimit,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        handler: @escaping @Sendable () -> Void
    ) {
        self.handler = handler
        // The timer keeps `self` alive until it fires or `call()` cancels it, so the limit always holds.
        let timer = Task {
            do { try await sleep(limit) } catch { return }
            self.call()
        }
        lock.withLock { self.timer = timer }
    }

    /// Runs the handler unless it already ran. Safe from any thread, any number of times.
    public func call() {
        let (run, timer): ((@Sendable () -> Void)?, Task<Void, Never>?) = lock.withLock {
            let pair = (handler, self.timer)
            handler = nil
            self.timer = nil
            return pair
        }
        timer?.cancel()
        run?()
    }
}
