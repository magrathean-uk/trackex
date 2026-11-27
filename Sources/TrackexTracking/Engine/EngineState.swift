import Foundation
import TrackexCore

/// What the engine keeps across launches: the boot the last launch ran in (for `LaunchCause`), the open
/// stay (so a relaunch mid-stay neither repeats the `arrived` marker nor loses `left`) and the commits the
/// store has not confirmed yet. The stay and the commits are saved in one write, so a process exit never
/// leaves a stay checkpoint whose marker was neither stored nor kept for replay (#143).
public struct EngineSnapshot: Sendable, Hashable, Codable {
    public var bootTime: TimeInterval?
    public var stay: Stay?
    /// Oldest first; nil when every accepted commit is stored (and in snapshots saved before #143).
    public var pending: [PendingCommit]?

    public init(bootTime: TimeInterval? = nil, stay: Stay? = nil, pending: [PendingCommit]? = nil) {
        self.bootTime = bootTime
        self.stay = stay
        self.pending = pending
    }
}

/// One commit the engine accepted and the store has not confirmed. A later launch replays it through the
/// sink, whose current zones and deletions apply and whose idempotency key drops a point it already holds.
/// Fixes inside the zones the engine knew are left out, so no interior position is kept outside the store.
public struct PendingCommit: Sendable, Hashable, Codable {
    public var id: Int
    public var points: [Point]
    public var endOfStream: Bool

    public init(id: Int, points: [Point], endOfStream: Bool) {
        self.id = id
        self.points = points
        self.endOfStream = endOfStream
    }
}

/// Synchronous storage for `EngineSnapshot`; the engine reads and writes it inside
/// `didFinishLaunching`, so it must not block on anything slow.
public protocol EngineStateStoring: Sendable {
    /// Nil when nothing was stored or the store is unreadable (for example before first unlock).
    func load() -> EngineSnapshot?
    func save(_ snapshot: EngineSnapshot)
}

/// `EngineStateStoring` in `UserDefaults`, as JSON under one key.
public struct UserDefaultsEngineStateStore: EngineStateStoring, @unchecked Sendable {
    public static let defaultKey = "trackex.engine.state"

    private let defaults: UserDefaults
    private let key: String

    /// `UserDefaults` is thread-safe; the wrapper only reads and writes one key.
    public init(defaults: UserDefaults = .standard, key: String = Self.defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    public func load() -> EngineSnapshot? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(EngineSnapshot.self, from: data)
    }

    public func save(_ snapshot: EngineSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: key)
    }
}
