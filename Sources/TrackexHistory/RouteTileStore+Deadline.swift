import Foundation
import TrackexCore

/// The wait for the hub before a map reload shows what is saved. A hub whose address drops packets answers nothing
/// at all, and each request would otherwise hold the saved map back for its whole timeout.
extension RouteTileStore {
    /// How the hub took the status read a refresh starts with.
    enum HubContact {
        /// It answered, or refused at once.
        case answered
        /// It was reached and sent no reply in time.
        case slow
        case unreachable
    }

    /// What the status read a refresh starts with found.
    struct RecoveryCheck {
        var recovery: RouteTileRecovery
        var contact: HubContact = .answered
    }

    /// No reply within `replyDeadline` from a hub whose connection was verified: it is slow, not out of reach.
    struct LateReply: Error {}

    /// `request`, cancelled when `replyDeadline` passes without its reply. It then fails as unreachable when no
    /// connection of this request was ever verified, and as `LateReply` otherwise.
    func inTime<Value: Sendable>(_ request: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let reach = HubReach()
        let deadline = replyDeadline
        return try await withThrowingTaskGroup(of: Value?.self) { group in
            group.addTask { try await HubReach.$current.withValue(reach) { try await request() } }
            group.addTask {
                try await Task.sleep(for: deadline)
                return nil
            }
            defer { group.cancelAll() }
            if let first = try await group.next(), let reply = first { return reply }
            if reach.hasReached { throw LateReply() }
            throw HubError.unreachable
        }
    }
}
