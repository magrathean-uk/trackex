import Foundation

/// Sends the watch's log for each waiting request. Retains failed requests and removes the immutable
/// snapshot when it was not queued.
public enum WatchLogTransfer {
    public static func sendPending(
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
