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
    /// True while the last stream ended on its own and nothing was recorded since: the next point starts a
    /// new segment. Nil otherwise, and in snapshots saved before this was kept.
    public var breakOwed: Bool?

    public init(
        bootTime: TimeInterval? = nil, stay: Stay? = nil, pending: [PendingCommit]? = nil, breakOwed: Bool? = nil
    ) {
        self.bootTime = bootTime
        self.stay = stay
        self.pending = pending
        self.breakOwed = breakOwed
    }
}

/// One commit the engine accepted and the store has not confirmed. A later launch replays it through the
/// sink, whose current zones and deletions apply and whose idempotency key drops a point it already holds.
/// The saved copy leaves out fixes inside the latest zones (the commit in memory keeps them), so no interior
/// position is kept outside the store.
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
    /// Nil when nothing is stored. Throws when a stored snapshot cannot be read now (before first unlock): the
    /// engine then writes nothing until a later load succeeds, so it never replaces a journal it has not read.
    func load() throws -> EngineSnapshot?
    /// Replaces the stored snapshot in one step; throws when it was not written.
    func save(_ snapshot: EngineSnapshot) throws
}

/// `EngineStateStoring` in one file, replaced atomically and readable from the first unlock on, so a background
/// relaunch after it reads the journal (#143 review). A file that is present but cannot be decoded is set aside
/// (`.damaged-<ms>`) and counts as missing. While the file does not exist yet, `legacy` (the store before the file) is
/// read instead, and it is cleared once the file has been written.
public struct FileEngineStateStore: EngineStateStoring {
    public let url: URL
    private let legacy: UserDefaultsEngineStateStore?

    public init(url: URL, legacy: UserDefaultsEngineStateStore? = nil) {
        self.url = url
        self.legacy = legacy
    }

    public func load() throws -> EngineSnapshot? {
        guard FileManager.default.fileExists(atPath: url.path) else { return try legacy?.load() }
        let data = try Data(contentsOf: url)
        do {
            return try JSONDecoder().decode(EngineSnapshot.self, from: data)
        } catch {
            // Each damaged copy is kept under its own name, so a second one never replaces the first. A copy that
            // cannot be moved is written over: it cannot be read either way, and the engine must keep saving.
            let aside = url.appendingPathExtension("damaged-\(Int64(Date().timeIntervalSince1970 * 1000))")
            try? FileManager.default.moveItem(at: url, to: aside)
            return nil
        }
    }

    public func save(_ snapshot: EngineSnapshot) throws {
        let data = try JSONEncoder().encode(snapshot)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS) || os(watchOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
        legacy?.clear()
    }
}

/// `EngineStateStoring` in `UserDefaults`, as JSON under one key. A write is not known to be on disk when `save`
/// returns, so the app keeps the state in `FileEngineStateStore` and reads this only to migrate.
public struct UserDefaultsEngineStateStore: EngineStateStoring, @unchecked Sendable {
    public static let defaultKey = "trackex.engine.state"

    private let defaults: UserDefaults
    private let key: String

    /// `UserDefaults` is thread-safe; the wrapper only reads and writes one key.
    public init(defaults: UserDefaults = .standard, key: String = Self.defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    public func load() throws -> EngineSnapshot? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(EngineSnapshot.self, from: data)
    }

    public func save(_ snapshot: EngineSnapshot) throws {
        defaults.set(try JSONEncoder().encode(snapshot), forKey: key)
    }

    func clear() {
        if defaults.object(forKey: key) != nil { defaults.removeObject(forKey: key) }
    }
}
