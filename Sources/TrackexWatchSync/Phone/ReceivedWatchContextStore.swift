import Foundation

/// The latest watch application context the phone received, with the phone's time of receipt, so a phone
/// screen can say what the watch last reported even after the phone app was relaunched.
public struct ReceivedWatchContext: Sendable, Hashable, Codable {
    public var installID: UUID
    public var state: WatchState
    /// The highest sequence the watch had assigned.
    public var lastSeq: Int
    /// The watch's floor (schema 2); nil for a schema 1 context and for a value saved by an older build.
    public var ackedSeq: Int?
    /// The phone's clock when the context arrived. The watch sends a context only when its state or counts
    /// change, so this is the last report, not the last time the phone heard from the watch.
    public var receivedAt: Date
    /// The phone's clock when anything last arrived from the watch: a context, a batch, a presence ping or a
    /// message. Nil for a value saved by an older build.
    public var lastWatchInboundAt: Date?

    public init(
        installID: UUID, state: WatchState, lastSeq: Int, ackedSeq: Int? = nil, receivedAt: Date,
        lastWatchInboundAt: Date? = nil
    ) {
        self.installID = installID
        self.state = state
        self.lastSeq = lastSeq
        self.ackedSeq = ackedSeq
        self.receivedAt = receivedAt
        self.lastWatchInboundAt = lastWatchInboundAt
    }

    public init(_ context: WatchContext, receivedAt: Date) {
        self.init(
            installID: context.installID, state: context.state, lastSeq: context.lastSeq, ackedSeq: context.ackedSeq,
            receivedAt: receivedAt, lastWatchInboundAt: receivedAt)
    }

    /// The context as the watch sent it.
    public var context: WatchContext {
        WatchContext(installID: installID, state: state, lastSeq: lastSeq, ackedSeq: ackedSeq)
    }
}

/// `ReceivedWatchContext` in `UserDefaults`. Every write posts `didChange` on the default notification centre.
public struct ReceivedWatchContextStore: @unchecked Sendable {
    public static let key = "watch.lastReceivedContext"
    public static let didChange = Notification.Name("trackex.watch.lastReceivedContextChanged")
    /// An inbound no later than this after the stored one is not written again, so a burst of batches costs
    /// one write; the time shown is at most this much behind.
    public static let inboundResolution: TimeInterval = 60

    /// Serialises the read-modify-write of `save` and `noteInbound` across every store value in the process.
    private static let lock = NSLock()

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> ReceivedWatchContext? {
        guard let data = defaults.data(forKey: Self.key) else { return nil }
        return try? JSONDecoder().decode(ReceivedWatchContext.self, from: data)
    }

    /// Saves a newly received context, keeping a later inbound time already recorded.
    public func save(_ context: ReceivedWatchContext) {
        let written = Self.lock.withLock {
            var merged = context
            let times = [context.lastWatchInboundAt, context.receivedAt, load()?.lastWatchInboundAt].compactMap { $0 }
            merged.lastWatchInboundAt = times.max()
            return write(merged)
        }
        if written { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }

    /// Records that something arrived from the watch at `date`. Nothing is recorded before the first context,
    /// which the Watch screen needs anyway.
    public func noteInbound(at date: Date) {
        let written = Self.lock.withLock {
            guard var context = load() else { return false }
            let last = context.lastWatchInboundAt ?? context.receivedAt
            guard date.timeIntervalSince(last) > Self.inboundResolution else { return false }
            context.lastWatchInboundAt = date
            return write(context)
        }
        if written { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }

    private func write(_ context: ReceivedWatchContext) -> Bool {
        guard let data = try? JSONEncoder().encode(context) else { return false }
        defaults.set(data, forKey: Self.key)
        return true
    }
}
