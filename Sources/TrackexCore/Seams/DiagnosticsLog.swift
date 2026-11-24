import Foundation

/// Kinds of diagnostics lines (interface 9).
public enum DiagnosticsKind: String, Sendable, Hashable, CaseIterable, Codable {
    case session, fix, transfer, heartbeat, launch, wake, zone, alert, rearm
    /// A finished import run: how many workouts and points, and how long it took.
    case `import`
}

public enum DiagnosticsValue: Sendable, Hashable {
    case string(String)
    case int(Int)
    /// A 64-bit integer, such as epoch milliseconds (Int is 32 bits on the watch, arm64_32).
    case int64(Int64)
    case double(Double)
    case bool(Bool)
}

public struct DiagnosticsEvent: Sendable, Hashable {
    /// Written as `t` in the JSON line.
    public var time: Date
    public var kind: DiagnosticsKind
    public var fields: [String: DiagnosticsValue]

    public init(time: Date = Date(), kind: DiagnosticsKind, fields: [String: DiagnosticsValue] = [:]) {
        self.time = time
        self.kind = kind
        self.fields = fields
    }
}

/// Appends one JSON line `{t, device, build, commit, kind, fields}` per event; the log adds
/// `device`, `build` and `commit` from the `BuildIdentity` it was made with. Never blocks the caller.
public protocol DiagnosticsLog: Sendable {
    func record(_ event: DiagnosticsEvent)
}
