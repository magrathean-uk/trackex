import Foundation

/// Watch to phone presence ping. The watch sends it as a message while the phone is
/// reachable, which wakes the phone app, and otherwise queues it with `transferUserInfo`, which iOS hands to the
/// app only when it next runs (`PresenceReach`); the dictionary is the same either way. The phone answers with a
/// `PresenceAnswer` that echoes the id and then publishes its whole context with a fresh heartbeat. It is a
/// WatchConnectivity control message beside the interface 7 bodies, like the pilot log request: its own key,
/// never the `payload` key, so neither side mistakes it for a batch.
public struct PresencePing: Sendable, Hashable, Codable {
    public static let key = "presence_ping"
    public static let sentAtKey = "sent_at"

    public var id: UUID
    /// The watch's clock when the ping was asked for.
    public var sentAt: Date

    public init(id: UUID = UUID(), sentAt: Date) {
        self.id = id
        self.sentAt = sentAt
    }

    /// The message or `transferUserInfo` dictionary: the id as a string and the send time in seconds since 1970.
    public var userInfo: [String: Any] {
        [Self.key: id.uuidString.lowercased(), Self.sentAtKey: sentAt.timeIntervalSince1970]
    }

    /// The ping in a received dictionary, with or without the watch's send stamp (`WatchErase.stamped`), or nil when
    /// the dictionary is anything else.
    public init?(userInfo: [String: Any]) {
        var userInfo = userInfo
        userInfo.removeValue(forKey: WatchErase.sentAtKey)
        guard userInfo.count == 2, let text = userInfo[Self.key] as? String, let id = UUID(uuidString: text),
              let seconds = userInfo[Self.sentAtKey] as? Double, seconds.isFinite else { return nil }
        self.init(id: id, sentAt: Date(timeIntervalSince1970: seconds))
    }
}
