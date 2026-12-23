import Foundation

/// A reset command in the WatchConnectivity envelope, independent of the phone's tracking context.
public struct WatchErase: Codable, Equatable, Sendable {
    public static let requestKey = "trackex.erase"
    public static let receiptKey = "trackex.erased"
    public static let sentAtKey = "trackex.watchSentAt"

    /// `info` as the watch sends it: with its own clock, which an erase receipt is compared with.
    public static func stamped(_ info: [String: Any], at now: Date = Date()) -> [String: Any] {
        var info = info
        info[sentAtKey] = now
        return info
    }

    public let id: UUID
    public let requestedAt: Date
    // A phone can reset repeatedly while offline. Only the outstanding chain needs to travel.
    // Optional so existing journals and older phone requests decode unchanged.
    public private(set) var supersededIDs: [UUID]?

    public func superseding(_ pending: Self) -> Self {
        guard pending.id != id else { return pending }
        var next = self
        next.supersededIDs = (pending.supersededIDs ?? []) + [pending.id]
        return next
    }

    public init(id: UUID = UUID(), requestedAt: Date = Date()) {
        self.id = id
        self.requestedAt = requestedAt
    }

    public init?(userInfo: [String: Any]) {
        guard let id = (userInfo[Self.requestKey] as? String).flatMap(UUID.init(uuidString:)),
              let date = userInfo[Self.requestKey + ".at"] as? Date else { return nil }
        self.init(id: id, requestedAt: date)
        if let raw = userInfo[Self.requestKey + ".supersedes"] {
            guard let strings = raw as? [String] else { return nil }
            let ids = strings.compactMap(UUID.init(uuidString:))
            guard ids.count == strings.count, !ids.contains(id) else { return nil }
            supersededIDs = ids
        }
    }

    public var userInfo: [String: Any] {
        var info: [String: Any] = [Self.requestKey: id.uuidString, Self.requestKey + ".at": requestedAt]
        info[Self.requestKey + ".supersedes"] = supersededIDs?.map(\.uuidString)
        return info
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
