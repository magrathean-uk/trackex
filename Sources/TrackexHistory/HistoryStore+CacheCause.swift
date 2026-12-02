import TrackexCore

extension HistoryStore {
    /// Errors after which the cached reply is still the best answer: no connection, a failing hub,
    /// a revoked, expired or removed pairing and a changed certificate. Refusals (4xx) and replies that do
    /// not match their schema are real errors.
    static func isServedFromCache(_ error: HubError) -> Bool {
        if error.holdsRecoveredHistory { return false }
        switch error {
        case .unreachable, .server, .unauthorized, .pinMismatch, .notPaired: return true
        default: return false
        }
    }

    static func cacheCause(_ error: HubError) -> HistoryCacheCause {
        if error.holdsRecoveredHistory { return .recoveryHeld }
        switch error {
        case .unauthorized: return .unauthorized
        case .pinMismatch: return .pinMismatch
        case .notPaired: return .notPaired
        default: return .unreachable
        }
    }
}
