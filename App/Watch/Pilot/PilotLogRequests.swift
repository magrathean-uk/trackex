import Foundation
import TrackexDiagnostics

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

    /// The default wait covers a full watch log (up to 20 MB of rotated files) over Bluetooth; a file that
    /// arrives after it is still kept and goes out with the next export or phone container pull.
    func request(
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

    func complete(id: String, result: Result<URL, any Error>) {
        guard let request = pending.removeValue(forKey: id) else { return }
        request.timeout.cancel()
        request.continuation.resume(with: result)
    }
}

/// Collects the phone snapshot and the received watch snapshot even if the request fails.
enum PilotLogExport {
    /// Removes every file in `directory` except `newest`, so the phone keeps only the latest watch export
    /// and each export shares only that one.
    static func keepOnly(_ newest: URL, in directory: URL) {
        let manager = FileManager.default
        let files = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.standardizedFileURL != newest.standardizedFileURL {
            try? manager.removeItem(at: file)
        }
    }

    @MainActor static func collect(
        request: () async throws -> Void, phone: () throws -> URL, watchDirectory: URL
    ) async throws -> (urls: [URL], watchIncomplete: Bool) {
        let incomplete: Bool
        do { try await request(); incomplete = false } catch { incomplete = true }
        let received = (try? FileManager.default.contentsOfDirectory(at: watchDirectory, includingPropertiesForKeys: nil)) ?? []
        // A watch log is shared only stripped, also one an older watch build wrote (round 3 blocker 6).
        let stripped = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-watch-logs-\(UUID().uuidString)")
        let copies = try received.sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { try LogStripping.strippedCopy(of: $0, into: stripped) }
        return ([try phone()] + copies, incomplete)
    }
}

/// Retains failed requests and removes the immutable snapshot when it was not queued.
enum PilotLogTransfer {
    static func sendPending(
        _ pending: inout Set<String>, snapshot: () throws -> URL, send: (URL, String) -> Bool
    ) throws {
        for id in Array(pending) {
            let url = try snapshot()
            if send(url, id) {
                pending.remove(id)
            } else {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            }
        }
    }
}
