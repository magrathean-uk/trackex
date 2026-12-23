import Foundation

/// Collects the phone snapshot and the received watch snapshot even if the request fails.
public enum LogExport {
    /// Removes every file in `directory` except `newest`, so the phone keeps only the latest watch export
    /// and each export shares only that one.
    public static func keepOnly(_ newest: URL, in directory: URL) {
        let manager = FileManager.default
        let files = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.standardizedFileURL != newest.standardizedFileURL {
            try? manager.removeItem(at: file)
        }
    }

    @MainActor public static func collect(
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
