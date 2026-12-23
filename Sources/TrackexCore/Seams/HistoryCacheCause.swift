/// Why a read was served from the disk cache.
public enum HistoryCacheCause: Sendable, Hashable {
    /// No connection or a failing hub: connectivity may return.
    case unreachable
    /// The hub is reachable but sent no first reply within the deadline: it is catching up.
    case slow
    /// The hub refused the bearer (401): the device needs pairing again.
    case unauthorized
    /// The hub's certificate no longer matches the pinned one: the device needs pairing again.
    case pinMismatch
    /// No credential is stored: the device is not paired.
    case notPaired
    /// Only independently safe local data is available while recovery is held.
    case recoveryHeld

    /// True when only pairing again can restore the connection.
    public var needsPairing: Bool { self == .notPaired || self == .unauthorized || self == .pinMismatch }

    /// The map's caption for a saved copy served for this cause.
    public var mapCaption: String {
        switch self {
        case .slow: "Showing saved map while the hub catches up"
        case .unreachable: "Offline: showing cached history"
        case .notPaired: "Not paired: showing cached history"
        case .unauthorized: "Pairing expired: showing cached history"
        case .pinMismatch: "Hub certificate changed: showing cached history"
        case .recoveryHeld: "Hub history is held during recovery"
        }
    }

    /// The day screen's label for a saved copy served for this cause.
    public var dayCaption: String {
        switch self {
        case .slow: "Saved copy, hub catching up"
        case .unreachable: "Saved copy, hub unreachable"
        case .notPaired: "Saved copy, not paired"
        case .unauthorized: "Saved copy, pairing expired"
        case .pinMismatch: "Saved copy, hub certificate changed"
        case .recoveryHeld: "Hub history is held during recovery"
        }
    }

    /// The day caption when nothing was saved for the day and only the phone's own points show.
    public var partialDayCaption: String { "Only this phone's points, \(statusPhrase)" }

    /// The status dot's spoken phrase while a saved copy shows for this cause.
    public var statusPhrase: String {
        switch self {
        case .slow: "hub catching up"
        case .unreachable: "hub unreachable"
        case .notPaired: "not paired"
        case .unauthorized: "pairing expired"
        case .pinMismatch: "hub certificate changed"
        case .recoveryHeld: "hub history held during recovery"
        }
    }

    /// The SF Symbol beside a caption for this cause.
    public var symbolName: String {
        switch self {
        case .slow: "clock.arrow.circlepath"
        case .unreachable: "wifi.slash"
        case .recoveryHeld: "lock.shield"
        case .notPaired, .unauthorized, .pinMismatch: "link.badge.plus"
        }
    }
}

/// Hub history withheld because a hub with managed recovery could not be verified, for another reason than a recovery
/// the hub itself reported. Whoever shows history withdraws it as for that one and can say what to do about it.
public struct HistoryHeld: Error, Sendable, Hashable {
    /// Why; nil when neither the connection nor the pairing is to blame (a reply that could not be read, an error of
    /// the phone's own store).
    public let cause: HistoryCacheCause?

    public init(cause: HistoryCacheCause?) { self.cause = cause }

    /// The hold `error` stands for: one of these, or the hub's own report of a recovery; nil for any other error.
    public init?(_ error: any Error) {
        if let held = error as? HistoryHeld {
            self = held
        } else if let error = error as? HubError, error.holdsRecoveredHistory {
            self.init(cause: .recoveryHeld)
        } else {
            return nil
        }
    }

    /// One sentence for the owner.
    public var detail: String {
        switch cause {
        case .recoveryHeld: "Trackex could not verify the hub’s recovery."
        case .unreachable: "History is held until the hub can be reached."
        case .slow: "History is held until the hub answers."
        case .notPaired, .unauthorized: "Pairing needed. History is held until this iPhone is paired with the hub again."
        case .pinMismatch: "The hub’s certificate changed. History is held until this iPhone is paired with the hub again."
        case nil: "History is held until it can be checked with the hub."
        }
    }
}
