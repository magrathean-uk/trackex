import Foundation

/// What the engine keeps across launches: the boot the last launch ran in (for `LaunchCause`) and
/// the open stay (so a relaunch mid-stay neither repeats the `arrived` marker nor loses `left`).
public struct EngineSnapshot: Sendable, Hashable, Codable {
    public var bootTime: TimeInterval?
    public var stay: Stay?

    public init(bootTime: TimeInterval? = nil, stay: Stay? = nil) {
        self.bootTime = bootTime
        self.stay = stay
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
