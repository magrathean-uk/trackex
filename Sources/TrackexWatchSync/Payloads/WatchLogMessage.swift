import Foundation

/// The phone asks for the watch's log with a queued user-info message, separate from the frozen application context.
public enum WatchLogMessage {
    /// The phone and an installed watch app of another version must agree on this key, so it keeps its first name.
    public static let requestKey = "pilot_log_request"

    public static func requestID(in message: [String: Any]) -> String? {
        guard message.count == 1, let id = message[requestKey] as? String, UUID(uuidString: id) != nil else { return nil }
        return id
    }
}
