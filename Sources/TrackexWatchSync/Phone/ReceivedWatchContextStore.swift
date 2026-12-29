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
    public var waitingPoints: Int?
    /// The phone's clock when the context arrived. The watch sends a context only when its state or counts
    /// change, so this is the last report, not the last time the phone heard from the watch.
    public var receivedAt: Date
    /// The latest time the watch is known to have sent anything: a presence ping's own send time or a batch's
    /// newest point, on the phone's clock when the watch gave none. Nil for a value saved by build 13, whose
    /// `receivedAt` then stands in; `unheard` when nothing dated has arrived. Never moves backwards.
    public var lastWatchInboundAt: Date?

    /// `lastWatchInboundAt` when the phone has no dated word from the watch.
    public static let unheard = Date.distantPast

    public init(
        installID: UUID, state: WatchState, lastSeq: Int, ackedSeq: Int? = nil, receivedAt: Date,
        lastWatchInboundAt: Date? = nil, waitingPoints: Int? = nil
    ) {
        self.installID = installID
        self.state = state
        self.lastSeq = lastSeq
        self.ackedSeq = ackedSeq
        self.waitingPoints = waitingPoints
        self.receivedAt = receivedAt
        self.lastWatchInboundAt = lastWatchInboundAt
    }

    /// A context received at `receivedAt`. `reportedAt` is when the watch sent it; nil when the context carries
    /// no time of its own (interface 7 has none), so a context queued before the watch went quiet is of unknown
    /// age and does not count as word from the watch.
    public init(_ context: WatchContext, receivedAt: Date, reportedAt: Date?) {
        self.init(
            installID: context.installID, state: context.state, lastSeq: context.lastSeq, ackedSeq: context.ackedSeq,
            receivedAt: receivedAt, lastWatchInboundAt: reportedAt ?? Self.unheard, waitingPoints: context.waitingPoints)
    }

    /// When the phone last had dated word from the watch, nil when it has none. A value saved by build 13 has
    /// only its receipt time, which counts, so an upgrade never loses the time it showed.
    public var heardAt: Date? {
        guard let lastWatchInboundAt else { return receivedAt }
        return lastWatchInboundAt == Self.unheard ? nil : lastWatchInboundAt
    }

    /// The context as the watch sent it.
    public var context: WatchContext {
        WatchContext(installID: installID, state: state, lastSeq: lastSeq, ackedSeq: ackedSeq, waitingPoints: waitingPoints)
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

    /// Saves a newly received context, keeping a later heard time already recorded (build 13's `receivedAt`
    /// included), so neither a late context nor a phone clock set back moves "last heard" backwards.
    public func save(_ context: ReceivedWatchContext) {
        let written = Self.lock.withLock {
            var merged = context
            let times = [context.heardAt, load()?.heardAt].compactMap { $0 }
            merged.lastWatchInboundAt = times.max() ?? ReceivedWatchContext.unheard
            return write(merged)
        }
        if written { Self.postOnMain(Self.didChange) }
    }

    /// Records word from the watch in a received WatchConnectivity dictionary at the time the watch sent it: a
    /// presence ping's `sent_at`, or a batch's newest point (it was sent after that). A time ahead of `now` counts
    /// as `now`. A dictionary with no time of its own is not recorded, and nor is anything older than the stored
    /// time, so a day-old queued ping or a duplicate batch never says the watch was heard now.
    public func noteInbound(_ dictionary: [String: Any], now: Date = Date()) {
        guard let sent = Self.sentAt(of: dictionary) else { return }
        noteInbound(at: min(sent, now))
    }

    /// `noteInbound(_:now:)` for a delivery already decoded.
    public func noteInbound(_ delivery: WatchDelivery, now: Date = Date()) {
        guard let sent = delivery.sentAt else { return }
        noteInbound(at: min(sent, now))
    }

    /// When the watch sent `dictionary`, as far as it says: nil for anything but a presence ping or a batch.
    static func sentAt(of dictionary: [String: Any]) -> Date? {
        if let ping = PresencePing(userInfo: dictionary) { return ping.sentAt }
        guard let body = try? WatchPayloadCodec.body(ofWatchTraffic: dictionary) else { return nil }
        return WatchDelivery(.batch(body)).sentAt
    }

    /// Records that the watch sent something at `date`. Nothing is recorded before the first context, which the
    /// Watch screen needs anyway, nor at or before the stored time.
    public func noteInbound(at date: Date) {
        let written = Self.lock.withLock {
            guard var context = load() else { return false }
            if let last = context.heardAt, date.timeIntervalSince(last) <= Self.inboundResolution { return false }
            context.lastWatchInboundAt = date
            return write(context)
        }
        if written { Self.postOnMain(Self.didChange) }
    }

    /// Posts on the main thread: observers (Settings, the Watch screen) write SwiftUI state, and the callers run on
    /// the WatchConnectivity delegate queue or the receiver actor. On the main thread already, it posts at once.
    static func postOnMain(_ name: Notification.Name) {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: name, object: nil)
        } else {
            DispatchQueue.main.async { NotificationCenter.default.post(name: name, object: nil) }
        }
    }

    /// `postOnMain` with a sender (the receiver actor).
    static func postOnMain(_ name: Notification.Name, object: some AnyObject & Sendable) {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: name, object: object)
        } else {
            DispatchQueue.main.async { NotificationCenter.default.post(name: name, object: object) }
        }
    }

    private func write(_ context: ReceivedWatchContext) -> Bool {
        guard let data = try? JSONEncoder().encode(context) else { return false }
        defaults.set(data, forKey: Self.key)
        return true
    }
}
