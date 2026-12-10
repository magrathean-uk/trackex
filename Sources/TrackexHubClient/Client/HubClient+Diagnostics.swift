import Foundation
import TrackexCore

extension HubClient {
    static func pairFailureFields(_ error: any Error) -> [String: DiagnosticsValue] {
        switch error {
        case let HubError.rejected(status, _, _): ["http_status": .int(status)]
        case let HubError.server(status, _): ["http_status": .int(status)]
        case HubError.pinMismatch: ["error_kind": .string("pin_mismatch")]
        case HubError.malformedReply: ["error_kind": .string("malformed_reply")]
        case is HubPairingSuperseded: ["error_kind": .string("superseded")]
        case is HubPairingNotSaved: ["error_kind": .string("not_saved")]
        case HubError.unauthorized: ["http_status": .int(401)]
        default: ["error_kind": .string("transport")]
        }
    }
}

/// A pairing reply that arrived after a newer pairing was started on this device; it was not stored.
public struct HubPairingSuperseded: Error, Equatable, Sendable {
    public init() {}
}

/// The hub granted a pairing but this device could not store it. The invitation is spent on the hub; pairing
/// again with the same invitation in this app session stores the held grant without redeeming it.
public struct HubPairingNotSaved: Error, Equatable, Sendable {
    public init() {}
}
