import Foundation
import HealthKit
import TrackexCore
import TrackexImport

/// Health import state kept in `UserDefaults`: the anchor and the imported route UUIDs. The phone
/// store is not part of `AppEnvironment`, so this folder keeps its own record; a route read again is
/// still dropped as duplicate points by `PointSink` (idempotency key).
struct DefaultsHealthState: HealthImportStateStoring, @unchecked Sendable {
    static let anchorKey = "import.health.anchor"
    static let routesKey = "import.health.routes"
    let defaults: UserDefaults

    func healthAnchor() async throws -> Data? { defaults.data(forKey: Self.anchorKey) }

    func setHealthAnchor(_ anchor: Data) async throws { defaults.set(anchor, forKey: Self.anchorKey) }

    func isRouteImported(_ uuid: UUID) async throws -> Bool {
        (defaults.stringArray(forKey: Self.routesKey) ?? []).contains(uuid.uuidString)
    }

    func markRouteImported(_ uuid: UUID, source: PointSource) async throws {
        var all = defaults.stringArray(forKey: Self.routesKey) ?? []
        if !all.contains(uuid.uuidString) { all.append(uuid.uuidString) }
        defaults.set(all, forKey: Self.routesKey)
    }
}

/// Asks for Health read access (workout routes and workouts), once.
struct HealthAccess: @unchecked Sendable {
    static let askedKey = "import.health.asked"
    let store: HKHealthStore
    let defaults: UserDefaults

    var available: Bool { HKHealthStore.isHealthDataAvailable() }
    var asked: Bool { defaults.bool(forKey: Self.askedKey) }

    /// Shows the system sheet at most once; a second call returns without asking.
    func requestOnce() async throws {
        guard available, !asked else { return }
        try await store.requestAuthorization(toShare: [], read: [HKSeriesType.workoutRoute(), HKObjectType.workoutType()])
        defaults.set(true, forKey: Self.askedKey)
    }
}

/// The shared Health import machinery: one coordinator per process, reached from `launch` and the screen.
@MainActor
final class ImportRuntime {
    private static var instance: ImportRuntime?

    let coordinator: HealthImportCoordinator
    let access: HealthAccess
    let sink: any PointSink
    let defaults: UserDefaults

    static func shared(for environment: AppEnvironment, defaults: UserDefaults = .standard) -> ImportRuntime {
        if let instance { return instance }
        let store = HKHealthStore()
        let source = HealthKitRouteSource(store: store)
        let importer = HealthRouteImporter(
            source: source, state: DefaultsHealthState(defaults: defaults), sink: environment.pointSink)
        let created = ImportRuntime(
            coordinator: HealthImportCoordinator(source: source, importer: importer, diagnostics: environment.diagnostics),
            access: HealthAccess(store: store, defaults: defaults), sink: environment.pointSink, defaults: defaults)
        instance = created
        return created
    }

    private init(coordinator: HealthImportCoordinator, access: HealthAccess, sink: any PointSink, defaults: UserDefaults) {
        self.coordinator = coordinator
        self.access = access
        self.sink = sink
        self.defaults = defaults
    }
}
