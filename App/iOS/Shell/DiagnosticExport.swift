import Foundation

/// The Diagnostics zones export in flight. Its file holds every zone's centre and the share sheet is what
/// deletes it, so a file written after the export was cancelled is deleted here and never handed on.
@MainActor
final class ZonesExportRun {
    private var task: Task<Void, Never>?

    func start(
        export: @escaping @MainActor () async throws -> URL,
        finished: @escaping @MainActor (Result<URL, any Error>) -> Void
    ) {
        task?.cancel()
        task = Task {
            do {
                let url = try await export()
                // The export does not stop for a cancellation, so its file may still arrive.
                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: url)
                } else {
                    finished(.success(url))
                }
            } catch {
                if !Task.isCancelled { finished(.failure(error)) }
            }
        }
    }

    func cancel() { task?.cancel() }

    /// Returns once the latest export has been handed on or cleaned up.
    func settled() async { await task?.value }
}
