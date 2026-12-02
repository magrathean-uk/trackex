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
