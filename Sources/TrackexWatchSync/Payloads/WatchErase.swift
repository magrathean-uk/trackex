import Foundation

/// A reset command in the WatchConnectivity envelope, independent of the phone's tracking context.
public struct WatchErase: Codable, Equatable, Sendable {
    public static let requestKey = "trackex.erase"
    public static let receiptKey = "trackex.erased"
    public static let sentAtKey = "trackex.watchSentAt"

    public let id: UUID
    public let requestedAt: Date

    public init(id: UUID = UUID(), requestedAt: Date = Date()) {
        self.id = id
        self.requestedAt = requestedAt
    }

    public init?(userInfo: [String: Any]) {
        guard let id = (userInfo[Self.requestKey] as? String).flatMap(UUID.init(uuidString:)),
              let date = userInfo[Self.requestKey + ".at"] as? Date else { return nil }
        self.init(id: id, requestedAt: date)
    }

    public var userInfo: [String: Any] {
        [Self.requestKey: id.uuidString, Self.requestKey + ".at": requestedAt]
    }

    public struct Receipt: Codable, Equatable, Sendable {
        public let id: UUID
        /// The watch's clock at the end of the erase. Outbound traffic uses that same clock.
        public let erasedAt: Date

        public init(id: UUID, erasedAt: Date = Date()) {
            self.id = id
            self.erasedAt = erasedAt
        }

        public init?(userInfo: [String: Any]) {
            guard let id = (userInfo[WatchErase.receiptKey] as? String).flatMap(UUID.init(uuidString:)),
                  let date = userInfo[WatchErase.receiptKey + ".at"] as? Date else { return nil }
            self.init(id: id, erasedAt: date)
        }

        public var userInfo: [String: Any] {
            [WatchErase.receiptKey: id.uuidString, WatchErase.receiptKey + ".at": erasedAt]
        }

        public func allowsTraffic(sentAt: Date?) -> Bool {
            sentAt.map { $0 >= erasedAt } ?? false
        }
    }
}
