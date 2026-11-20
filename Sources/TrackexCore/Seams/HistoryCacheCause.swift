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

    /// True when only pairing again can restore the connection.
    public var needsPairing: Bool { self != .unreachable && self != .slow }

    /// The map's caption for a saved copy served for this cause.
    public var mapCaption: String {
        self == .slow ? "Showing saved map while the hub catches up" : "Offline: showing cached history"
    }
}
