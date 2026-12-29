import Foundation
import TrackexCore

/// The app's record of its Health import: the anchor and the imported routes in the phone store, and beside them, in
/// `UserDefaults`, whether Health ever handed over a route and which routes it could not read.
///
/// Until now the anchor and the routes were in `UserDefaults` too, where the list was read and written whole for
/// every route. The first use moves them into the store. Without a store (a stand-in environment) they stay there.
public struct HealthImportState: HealthImportStateStoring, @unchecked Sendable {
    public static let anchorKey = "import.health.anchor"
    public static let routesKey = "import.health.routes"
    /// Set when any trigger (launch, background delivery or the button) imports a route: reading works.
    public static let workedKey = "import.health.worked"
    /// Per route that could not be read: how often it counted, and when it last did.
    static let unreadableKey = "import.health.unreadable"
    /// Runs can follow each other within seconds, so a failed read counts once in this time.
    static let retryInterval: TimeInterval = 20 * 3600

    private let defaults: UserDefaults
    private let store: (any HealthImportStateStoring)?
    private let now: @Sendable () -> Date

    public init(
        defaults: UserDefaults, store: (any HealthImportStateStoring)?, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.defaults = defaults
        self.store = store
        self.now = now
    }

    /// True when an earlier build left a record in `UserDefaults`.
    public static func hasLegacyRecord(_ defaults: UserDefaults) -> Bool {
        defaults.data(forKey: anchorKey) != nil || !(defaults.stringArray(forKey: routesKey) ?? []).isEmpty
    }

    /// The store, once it has what an earlier build kept in `UserDefaults`; that copy goes only after the store has it.
    private func moved() async throws -> (any HealthImportStateStoring)? {
        guard let store else { return nil }
        if Self.hasLegacyRecord(defaults) {
            let routes = (defaults.stringArray(forKey: Self.routesKey) ?? []).compactMap { UUID(uuidString: $0) }
            try await store.adoptHealthState(anchor: defaults.data(forKey: Self.anchorKey), routes: routes)
            defaults.removeObject(forKey: Self.anchorKey)
            defaults.removeObject(forKey: Self.routesKey)
        }
        return store
    }

    public func healthAnchor() async throws -> Data? {
        if let store = try await moved() { return try await store.healthAnchor() }
        return defaults.data(forKey: Self.anchorKey)
    }

    public func setHealthAnchor(_ anchor: Data) async throws {
        if let store = try await moved() { return try await store.setHealthAnchor(anchor) }
        defaults.set(anchor, forKey: Self.anchorKey)
    }

    public func isRouteImported(_ uuid: UUID) async throws -> Bool {
        if let store = try await moved() { return try await store.isRouteImported(uuid) }
        return (defaults.stringArray(forKey: Self.routesKey) ?? []).contains(uuid.uuidString)
    }

    public func importedRoutes(among uuids: [UUID]) async throws -> Set<UUID> {
        if let store = try await moved() { return try await store.importedRoutes(among: uuids) }
        let recorded = Set(defaults.stringArray(forKey: Self.routesKey) ?? [])
        return Set(uuids.filter { recorded.contains($0.uuidString) })
    }

    public func markRouteImported(_ uuid: UUID, source: PointSource) async throws {
        try await record(uuid, source: source)
        defaults.set(true, forKey: Self.workedKey)
    }

    public func markRouteExhausted(_ uuid: UUID) async throws {
        try await record(uuid, source: .health)
    }

    private func record(_ uuid: UUID, source: PointSource) async throws {
        if let store = try await moved() {
            try await store.markRouteImported(uuid, source: source)
        } else {
            var all = defaults.stringArray(forKey: Self.routesKey) ?? []
            if !all.contains(uuid.uuidString) { all.append(uuid.uuidString) }
            defaults.set(all, forKey: Self.routesKey)
        }
        var failed = unreadable
        if failed.removeValue(forKey: uuid.uuidString) != nil { defaults.set(failed, forKey: Self.unreadableKey) }
    }

    public func routeReadFailed(_ uuid: UUID) async throws -> Int {
        var failed = unreadable
        let time = now().timeIntervalSince1970
        var entry = failed[uuid.uuidString] ?? [0, 0]
        // A clock set back counts as time passed, so a route is never stuck behind a date in the future.
        if entry[0] == 0 || abs(time - entry[1]) >= Self.retryInterval {
            entry = [entry[0] + 1, time]
            failed[uuid.uuidString] = entry
            defaults.set(failed, forKey: Self.unreadableKey)
        }
        return Int(entry[0])
    }

    private var unreadable: [String: [Double]] {
        (defaults.dictionary(forKey: Self.unreadableKey) as? [String: [Double]] ?? [:]).filter { $0.value.count == 2 }
    }
}
