import Foundation

/// Loads Days after uploads at most once a minute, as the Map does (`MapModel.refreshAfterUpload`): a drive uploads a
/// point every few seconds, and each load reads the whole index. Uploads inside the minute are not lost: one more load
/// runs when it ends.
@MainActor
final class DaysUploadRefresh {
    static let interval: Duration = .seconds(60)

    private let now: @MainActor () -> ContinuousClock.Instant
    private let sleep: @Sendable (Duration) async throws -> Void
    private var last: ContinuousClock.Instant?
    private var trailing: Task<Void, Never>?

    init(
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.now = now
        self.sleep = sleep
    }

    /// An upload was acknowledged: loads now, or once when the minute since the last such load has passed.
    func uploaded(_ load: @escaping @MainActor () async -> Void) async {
        guard trailing == nil else { return }
        let wait = last.map { Self.interval - $0.duration(to: now()) } ?? .zero
        guard wait > .zero else {
            await run(load)
            return
        }
        trailing = Task {
            try? await sleep(wait)
            trailing = nil
            await run(load)
        }
    }

    private func run(_ load: @MainActor () async -> Void) async {
        last = now()
        await load()
    }
}
