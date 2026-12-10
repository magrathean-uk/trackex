import Foundation
import TrackexWatchSync

struct WatchEraseDelivery: Sendable {
    enum Outcome: Equatable, Sendable { case erased, queued, noWatch }
    enum Failure: Error { case watchCouldNotErase }

    let queue: @Sendable (WatchErase) throws -> Void
    /// Nil when there is no immediate reply. The durable queue already has the request.
    let eraseNow: @Sendable (WatchErase) async throws -> Outcome?

    func send(_ request: WatchErase) async throws -> Outcome {
        try queue(request)
        return try await eraseNow(request) ?? .queued
    }
}
