import Foundation
import Synchronization

/// Why a flush starts. New points and Send again respect the backoff; a relaunch or a background
/// URLSession wake is a fresh chance the system granted, so it clears the backoff first.
public enum OutboxFlushTrigger: Sendable, Hashable {
    case newPoints
    case relaunch
    case backgroundSession
    case sendAgain

    var clearsBackoff: Bool { self == .relaunch || self == .backgroundSession }
}

/// Points in a flush where a test can stop the outbox as if the process died (see `CrashSafety`).
enum OutboxStep: Sendable, Hashable {
    /// A batch operation was formed and committed; nothing was sent.
    case batchFormed(Int64)
    /// The operation is marked in flight; its points are not yet read and nothing was sent.
    case inFlight(Int64)
    /// The hub replied with success; the store is not yet updated.
    case replied(Int64)
    /// A rescue's acknowledgement is committed; its old background task is not yet cancelled.
    case rescueAcknowledged(Int64)
    /// The rescued task was cancelled; its landing window is not yet stored.
    case rescueCancelled(Int64)
}

/// Exponential backoff after the hub was unreachable or failed: `initial`, doubled per failure, at
/// most `maximum`.
public struct OutboxBackoff: Sendable, Hashable {
    public var initial: TimeInterval
    public var maximum: TimeInterval

    public init(initial: TimeInterval = 5, maximum: TimeInterval = 600) {
        self.initial = initial
        self.maximum = maximum
    }

    func delay(afterFailures failures: Int) -> TimeInterval {
        let exponent = Double(min(max(failures - 1, 0), 30))
        return min(maximum, initial * pow(2, exponent))
    }

    /// 4xx replies that say "not now" rather than "never": timeout, too early, too many requests.
    /// They back off and retry; every other 4xx except 401 quarantines.
    static let retryableStatuses: Set<Int> = [408, 425, 429]
}

/// Runs `body` with time the system grants to finish it (in the app, a `UIApplication` background
/// task). The default simply runs it.
public typealias OutboxBackgroundTime = @Sendable (_ body: @Sendable () async throws -> Void) async throws -> Void

/// Set when the time `OutboxBackgroundTime` granted is about to run out: the app is about to be suspended.
/// The app's grant binds one as `current` around the body it runs and calls `expire()` from the system's
/// expiration handler; the outbox then cancels an in-process upload and hands its batch to the background
/// session before the body returns.
public final class BackgroundTimeExpiry: Sendable {
    @TaskLocal public static var current: BackgroundTimeExpiry?

    private let state = Mutex<(expired: Bool, handlers: [@Sendable () -> Void])>((false, []))

    public init() {}

    public var hasExpired: Bool { state.withLock { $0.expired } }

    /// Runs every registered handler once; later calls do nothing.
    public func expire() {
        let handlers = state.withLock { state -> [@Sendable () -> Void] in
            guard !state.expired else { return [] }
            state.expired = true
            defer { state.handlers = [] }
            return state.handlers
        }
        for handler in handlers { handler() }
    }

    /// Runs `handler` on expiry, or at once when it has already expired.
    func onExpiry(_ handler: @escaping @Sendable () -> Void) {
        let now = state.withLock { state -> Bool in
            if state.expired { return true }
            state.handlers.append(handler)
            return false
        }
        if now { handler() }
    }
}

/// Thrown by the test fault hook: the outbox stops as if the process died, writing nothing more.
struct OutboxAbort: Error {}

/// The head batch is with the background uploader: the pass stops without backing off, and its
/// completion continues the flush.
struct OutboxWaiting: Error {}

/// Fan-out of change ticks. Each subscriber gets one tick at once and then one per change; a burst
/// of changes may merge into one tick.
final class ChangeSignals: Sendable {
    private let continuations = Mutex<[UUID: AsyncStream<Void>.Continuation]>([:])

    func subscribe() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuations.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            _ = self?.continuations.withLock { $0.removeValue(forKey: id) }
        }
        continuation.yield()
        return stream
    }

    func send() {
        for continuation in continuations.withLock({ Array($0.values) }) {
            continuation.yield()
        }
    }
}
