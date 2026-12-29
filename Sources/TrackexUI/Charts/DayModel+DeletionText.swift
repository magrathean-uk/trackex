import Foundation

extension DayModel {
    /// The deletion's state as the log names it.
    var stateName: String {
        switch deletion {
        case .idle: "idle"
        case .confirming: "confirming"
        case .running: "running"
        case .pending: "pending"
        case .confirmed: "confirmed"
        case .refused: "refused"
        case .failed: "failed"
        }
    }

    /// `.refused` covers every quarantined deletion, not only a hub's refusal, so this claims no answer from the hub.
    private static let unconfirmedText = "Removed from this iPhone. The hub has not confirmed the deletion."

    /// Text for the deletion banner, nil when no deletion has started.
    public var deletionBanner: String? {
        switch deletion {
        case .pending: "Deletion pending on hub. The hub removes it when next reachable, so keep Trackex installed until then."
        case .confirmed: "Deleted on the hub"
        case .refused: Self.unconfirmedText
        case .confirming where refusedByHub: Self.unconfirmedText
        case let .failed(message): message
        case .idle, .confirming, .running: nil
        }
    }
}
