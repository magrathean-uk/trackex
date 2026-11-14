import Foundation

/// Pilot log requests use queued user-info messages, separate from the frozen application context.
enum PilotLogMessage {
    static let requestKey = "pilot_log_request"

    static func requestID(in message: [String: Any]) -> String? {
        guard message.count == 1, let id = message[requestKey] as? String, UUID(uuidString: id) != nil else { return nil }
        return id
    }
}

/// A phone export waits for the matching file to be saved. An unavailable watch fails visibly and can
/// be retried; an older file or a late reply to a timed-out request never completes a different export.
actor PilotLogRequests {
    enum Failure: LocalizedError, Equatable {
        case unavailable
        case timedOut

        var errorDescription: String? {
            switch self {
            case .unavailable: "Watch log transfer is unavailable. Open both apps and retry Export logs."
            case .timedOut: "Watch logs have not arrived. Keep both apps open and retry Export logs."
            }
        }
    }

    private struct Pending {
        let continuation: CheckedContinuation<URL, any Error>
        let timeout: Task<Void, Never>
    }

    private var pending: [String: Pending] = [:]

    func request(
        timeout: Duration = .seconds(30), send: @Sendable (String) throws -> Void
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

    func complete(id: String, result: Result<URL, any Error>) {
        guard let request = pending.removeValue(forKey: id) else { return }
        request.timeout.cancel()
        request.continuation.resume(with: result)
    }
}
