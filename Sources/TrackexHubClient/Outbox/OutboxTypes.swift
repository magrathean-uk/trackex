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
