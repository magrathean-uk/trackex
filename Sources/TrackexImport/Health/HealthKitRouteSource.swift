#if os(iOS)
import CoreLocation
import Foundation
import HealthKit

/// HealthKit behind `HealthRouteSource`: an anchored query over `HKSeriesType.workoutRoute()`, each
/// route read with `HKWorkoutRouteQuery`, and an observer query with immediate background delivery.
public final class HealthKitRouteSource: HealthRouteSource, @unchecked Sendable {
    private let store: HKHealthStore
    private let routeType = HKSeriesType.workoutRoute()
    private let lock = NSLock()
    private var routes: [UUID: HKWorkoutRoute] = [:]
    private var observerQuery: HKObserverQuery?

    public init(store: HKHealthStore = HKHealthStore()) {
        self.store = store
    }

    public func routes(since anchor: Data?) async throws -> HealthRouteBatch {
        let hkAnchor = try anchor.flatMap {
            try NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: $0)
        }
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKAnchoredObjectQuery(
                type: routeType, predicate: nil, anchor: hkAnchor, limit: HKObjectQueryNoLimit
            ) { [self] _, added, _, newAnchor, error in
                if let error { return continuation.resume(throwing: Self.map(error)) }
                let found = (added ?? []).compactMap { $0 as? HKWorkoutRoute }
                do {
                    let data = try NSKeyedArchiver.archivedData(
                        withRootObject: newAnchor as Any, requiringSecureCoding: true)
                    lock.withLock { for route in found { routes[route.uuid] = route } }
                    continuation.resume(returning: HealthRouteBatch(routeIDs: found.map(\.uuid), newAnchor: data))
                } catch {
                    continuation.resume(throwing: HealthImportError.readFailed(String(describing: error)))
                }
            }
            store.execute(query)
        }
    }

    public func points(ofRoute id: UUID) async throws -> [HealthRoutePoint] {
        guard let route = lock.withLock({ routes[id] }) else {
            throw HealthImportError.readFailed("route \(id) was not returned by the anchored query")
        }
        // A cancel stops the query, and the read ends at once whether or not HealthKit calls back.
        let once = ResumeOnce<[HealthRoutePoint]>()
        let collector = LocationCollector()
        let query = HKWorkoutRouteQuery(route: route) { _, locations, done, error in
            if let error { return once.resume(.failure(Self.map(error))) }
            if let points = collector.add(locations ?? [], done: done) { once.resume(.success(points)) }
        }
        let store = store
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                once.attach(continuation)
                store.execute(query)
            }
        } onCancel: {
            store.stop(query)
            once.resume(.failure(CancellationError()))
        }
    }

    public func startBackgroundDelivery(
        onChange: @escaping @Sendable (_ finished: @escaping @Sendable () -> Void) -> Void
    ) async throws {
        let query = HKObserverQuery(sampleType: routeType, predicate: nil) { _, completion, error in
            guard error == nil else { return completion() }
            nonisolated(unsafe) let finish = completion
            onChange { finish() }
        }
        store.execute(query)
        lock.withLock { observerQuery = query }
        try await store.enableBackgroundDelivery(for: routeType, frequency: .immediate)
    }

    private static func map(_ error: Error) -> HealthImportError {
        if let hk = error as? HKError, hk.code == .errorDatabaseInaccessible { return .storeInaccessible }
        return .readFailed(String(describing: error))
    }
}

private final class LocationCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var points: [HealthRoutePoint] = []

    /// Returns every point once `done` is true, nil before.
    func add(_ locations: [CLLocation], done: Bool) -> [HealthRoutePoint]? {
        lock.withLock {
            points += locations.map {
                HealthRoutePoint(
                    timestamp: $0.timestamp, latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude,
                    altitude: $0.verticalAccuracy >= 0 ? $0.altitude : nil, horizontalAccuracy: $0.horizontalAccuracy,
                    speed: $0.speed, course: $0.course)
            }
            return done ? points : nil
        }
    }
}
#endif
