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
    /// The phone's clock when the context arrived.
    public var receivedAt: Date

    public init(installID: UUID, state: WatchState, lastSeq: Int, ackedSeq: Int? = nil, receivedAt: Date) {
        self.installID = installID
        self.state = state
        self.lastSeq = lastSeq
        self.ackedSeq = ackedSeq
        self.receivedAt = receivedAt
    }

    public init(_ context: WatchContext, receivedAt: Date) {
        self.init(
            installID: context.installID, state: context.state, lastSeq: context.lastSeq, ackedSeq: context.ackedSeq,
            receivedAt: receivedAt)
    }

    /// The context as the watch sent it.
    public var context: WatchContext {
        WatchContext(installID: installID, state: state, lastSeq: lastSeq, ackedSeq: ackedSeq)
    }
}

/// `ReceivedWatchContext` in `UserDefaults`. Every save posts `didChange` on the default notification centre.
public struct ReceivedWatchContextStore: @unchecked Sendable {
    public static let key = "watch.lastReceivedContext"
    public static let didChange = Notification.Name("trackex.watch.lastReceivedContextChanged")

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> ReceivedWatchContext? {
        guard let data = defaults.data(forKey: Self.key) else { return nil }
        return try? JSONDecoder().decode(ReceivedWatchContext.self, from: data)
    }

    public func save(_ context: ReceivedWatchContext) {
        guard let data = try? JSONEncoder().encode(context) else { return }
        defaults.set(data, forKey: Self.key)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }
}
