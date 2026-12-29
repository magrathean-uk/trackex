import Foundation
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

    /// Why only the phone's own points can answer a day after `error`; nil for an error the day read passes on.
    static func phoneOnlyCause(_ error: any Error) -> HistoryCacheCause? {
        if let held = HistoryHeld(error) { return held.cause ?? .recoveryHeld }
        guard let error = error as? HubError, isServedFromCache(error) else { return nil }
        return cacheCause(error)
    }

    /// What a read of managed history fails with after `error`: the history stays withheld, with the cause the owner
    /// can act on. The kind of error goes to the diagnostics log, once until a read succeeds or fails another way.
    func heldHistory(after error: any Error) -> HistoryHeld {
        let kind = Self.kind(of: error)
        if kind != lastHeldKind {
            lastHeldKind = kind
            diagnostics?.record(DiagnosticsEvent(kind: .session, fields: [
                "event": .string("history_held"), "error": .string(kind)
            ]))
        }
        switch error as? HubError {
        case nil, .rejected, .malformedReply: return HistoryHeld(cause: nil)
        case let error?: return HistoryHeld(cause: Self.cacheCause(error))
        }
    }

    /// Fixed words, a status or an error code: never a hub address, a day or a message.
    private static func kind(of error: any Error) -> String {
        guard let hubError = error as? HubError else {
            let error = error as NSError
            return "\(error.domain)_\(error.code)"
        }
        return switch hubError {
        case .notPaired: "not_paired"
        case .unauthorized: "unauthorized"
        case .pinMismatch: "pin_mismatch"
        case .unreachable: "unreachable"
        case let .rejected(status, _, _): "rejected_\(status)"
        case let .server(status, _): "server_\(status)"
        case .malformedReply: "malformed_reply"
        }
    }
}

// MARK: Dropping what is saved

extension HistoryStore {
    /// Clears the `ETag` of every cached query the deletion can have changed, so the next read
    /// refetches each of its pages; until then the cached items remain the offline fallback, scrubbed when
    /// the deletion was stored.
    public func invalidate(after target: DeletionTarget) async {
        guard !stopped else { return }
        // Tags that cannot even be listed cannot be forgotten: nothing saved is trusted then.
        guard let saved = try? cache.listedKeys() else {
            purgeCache()
            return
        }
        for key in saved where key.isAffected(by: target) {
            switch key {
            case .days: cache.forgetTags(key, as: DaySummaryRecord.self)
            case .day: cache.forgetTags(key, as: Point.self)
            case .tracks: cache.forgetTags(key, as: DayTrackRecord.self)
            }
        }
    }

    func purgeCache() {
        cachePurges += 1
        cache.removeAll()
    }
}
