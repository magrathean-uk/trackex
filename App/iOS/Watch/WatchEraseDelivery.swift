import Foundation
import TrackexWatchSync

struct WatchEraseDelivery: Sendable {
    enum Outcome: Equatable, Sendable { case erased, queued, noWatch }

    let queue: @Sendable (WatchErase) throws -> Void
    /// Nil when there is no immediate reply. The durable queue already has the request.
    let eraseNow: @Sendable (WatchErase) async -> Outcome?

    func send(_ request: WatchErase) async throws -> Outcome {
        try queue(request)
        return await eraseNow(request) ?? .queued
    }
}
