import Foundation

/// The phone's memory of its last reset, for Watches that have not erased their data yet. WatchConnectivity reaches
/// only the active Watch and does not say which one it is, so the first receipt speaks for one Watch and not for a
/// second paired one. What tells them apart is the install: an erased Watch comes back with a new `install_id`, so one
/// the phone knew before the reset is a Watch that still has to erase.
public struct WatchEraseRecord: Codable, Sendable {
    /// What to do with something a Watch sent.
    public enum Verdict: Equatable, Sendable {
        case accept
        case refuse
        /// It comes from a Watch that still holds data from before the reset: refuse it and send the request again.
        case eraseFirst(WatchErase)
    }

    /// A batch from an install the phone never met is old when it holds a fix older than the reset by more than this.
    /// The margin is for a fix Core Location hands over again just after an erase.
    static let fixMargin: TimeInterval = 10 * 60

    public let request: WatchErase
    public private(set) var receipt: WatchErase.Receipt?
    /// The active Watch had no Trackex app at the reset, so nobody was there to confirm it.
    private var withoutWatch: Bool?
    /// The installs the phone had heard from before the reset, those of earlier resets included. Optional, as is
    /// `withoutWatch`, so records written before they were added still decode.
    private var earlierInstalls: Set<UUID>?

    public init(request: WatchErase, after previous: Self? = nil, seenInstalls: Set<UUID> = []) {
        self.request = request
        earlierInstalls = seenInstalls.union(previous?.earlierInstalls ?? [])
    }

    /// The request the active Watch still has to confirm.
    public var pending: WatchErase? { receipt == nil && withoutWatch != true ? request : nil }

    public mutating func acknowledge(_ receipt: WatchErase.Receipt) {
        guard pending?.id == receipt.id else { return }
        self.receipt = receipt
    }

    /// The active Watch has no Trackex app: nothing waits for its answer, and a Watch that turns up later is judged by
    /// its install and its fixes.
    public mutating func settleWithoutWatch() {
        if receipt == nil { withoutWatch = true }
    }

    /// Whether something sent at `sentAt` (the Watch's clock) can come from after the reset.
    public func allowsTraffic(sentAt: Date?) -> Bool {
        if withoutWatch == true { return sentAt.map { $0 >= request.requestedAt } ?? false }
        return receipt?.allowsTraffic(sentAt: sentAt) ?? false
    }

    /// `install` is nil for what carries none (a presence ping); `oldestFix` is a batch's earliest point.
    public func verdict(install: UUID?, oldestFix: Date?, sentAt: Date?) -> Verdict {
        guard allowsTraffic(sentAt: sentAt) else { return .refuse }
        guard let install else { return .accept }
        let old = oldestFix.map { $0 < request.requestedAt.addingTimeInterval(-Self.fixMargin) } ?? false
        return old || earlierInstalls?.contains(install) == true ? .eraseFirst(request) : .accept
    }
}
