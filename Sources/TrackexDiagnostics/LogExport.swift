import Foundation

/// Collects the phone snapshot and the received watch snapshot even if the request fails. The watch part is
/// incomplete when the request fails or no received file can be listed and read in full.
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
        var incomplete = false
        do { try await request() } catch { incomplete = true }
        let received = (try? FileManager.default.contentsOfDirectory(at: watchDirectory, includingPropertiesForKeys: nil)) ?? []
        if received.isEmpty { incomplete = true }
        // A watch log is shared only stripped, also one an older watch build wrote (round 3 blocker 6).
        let stripped = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-watch-logs-\(UUID().uuidString)")
        var copies: [URL] = []
        for file in received.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            do { copies.append(try LogStripping.strippedCopy(of: file, into: stripped)) } catch { incomplete = true }
        }
        return ([try phone()] + copies, incomplete)
    }
}
