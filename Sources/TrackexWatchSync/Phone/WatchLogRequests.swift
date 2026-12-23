import Foundation

/// A phone export waits for the matching file to be saved. An unavailable watch fails visibly and can
/// be retried; an older file or a late reply to a timed-out request never completes a different export.
public actor WatchLogRequests {
    public enum Failure: LocalizedError, Equatable {
        case unavailable
        case timedOut

        public var errorDescription: String? {
            switch self {
            case .unavailable: "Watch log transfer is unavailable. Open both apps and try Export Logs again."
            case .timedOut: "Watch logs have not arrived yet. They are kept when they arrive; export again later."
            }
        }
    }

    private struct Pending {
        let continuation: CheckedContinuation<URL, any Error>
        let timeout: Task<Void, Never>
    }

    private var pending: [String: Pending] = [:]

    public init() {}

    /// The default wait covers a full watch log (up to 20 MB of rotated files) over Bluetooth; a file that
    /// arrives after it is still kept and goes out with the next export or phone container pull.
    public func request(
        timeout: Duration = .seconds(120), send: @Sendable (String) throws -> Void
    ) async throws -> URL {
        let id = UUID().uuidString
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                let timer = Task {
                    do { try await Task.sleep(for: timeout) } catch { return }
                    complete(id: id, result: .failure(Failure.timedOut))
                }
                pending[id] = Pending(continuation: continuation, timeout: timer)
                do { try send(id) } catch { complete(id: id, result: .failure(error)) }
            }
        } onCancel: {
            Task { await self.complete(id: id, result: .failure(CancellationError())) }
        }
    }

    public func complete(id: String, result: Result<URL, any Error>) {
        guard let request = pending.removeValue(forKey: id) else { return }
        request.timeout.cancel()
        request.continuation.resume(with: result)
    }
}
