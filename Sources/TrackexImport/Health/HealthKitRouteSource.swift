#if os(iOS)
import Foundation
import HealthKit

/// HealthKit behind `HealthRouteSource`: an anchored query over `HKSeriesType.workoutRoute()`, each
/// route read with `HKWorkoutRouteQuery`, and an observer query with immediate background delivery. What needs no
/// HealthKit is in `HealthQueryParts.swift`, where the tests reach it.
public final class HealthKitRouteSource: HealthRouteSource, @unchecked Sendable {
    private let store: HKHealthStore
    private let routeType = HKSeriesType.workoutRoute()
    private let lock = NSLock()
    /// The route objects of the batches still in use (`HealthRouteHandles`).
    private let handles = HealthRouteHandles()
    private var observerQuery: HKObserverQuery?
    private var deliveryFailed: (@Sendable (HealthImportError, Bool) -> Void)?

    public init(store: HKHealthStore = HKHealthStore()) {
        self.store = store
    }

    public func routes(since anchor: Data?) async throws -> HealthRouteBatch {
        let hkAnchor = try HealthAnchorCoding.anchor(HKQueryAnchor.self, from: anchor)
        // A cancel stops the query and the read ends at once; a late answer is ignored.
        let once = ResumeOnce<HealthRouteBatch>()
        let generation = handles.generation
        let query = HKAnchoredObjectQuery(
            type: routeType, predicate: nil, anchor: hkAnchor, limit: HKObjectQueryNoLimit
        ) { [self] _, added, _, newAnchor, error in
            guard !once.isFinished else { return }
            if let error { return once.resume(.failure(Self.map(error))) }
            let found = (added ?? []).compactMap { $0 as? HKWorkoutRoute }
            do {
                let data = try HealthAnchorCoding.data(newAnchor)
                // Nil after a reset: a late answer keeps no route and counts as cancelled. An answer dropped because
                // the run was cancelled releases its routes with its batch.
                guard let lease = handles.lease(found.map { ($0.uuid, $0) }, generation: generation) else {
                    return once.resume(.failure(CancellationError()))
                }
                once.resume(.success(HealthRouteBatch(routeIDs: found.map(\.uuid), newAnchor: data, lease: lease)))
            } catch {
                once.resume(.failure(Self.map(error)))
            }
        }
        return try await run(query, once)
    }

    public func points(ofRoute id: UUID) async throws -> [HealthRoutePoint] {
        guard let route = handles.handle(id) as? HKWorkoutRoute else {
            throw HealthImportError.readFailed("route \(id) was not returned by the anchored query")
        }
        // A cancel stops the query, and the read ends at once whether or not HealthKit calls back.
        let once = ResumeOnce<[HealthRoutePoint]>()
        let collector = LocationCollector()
        let query = HKWorkoutRouteQuery(route: route) { _, locations, done, error in
            if let error { return once.resume(.failure(Self.map(error))) }
            if let points = collector.add(locations ?? [], done: done) { once.resume(.success(points)) }
        }
        return try await run(query, once)
    }

    /// The time zone of the workout the route belongs to. A route does not name its workout, so it is the one the same
    /// app saved over the same time. Only a locked store is an error: without the zone the import has other ways.
    public func timeZone(ofRoute id: UUID) async throws -> TimeZone? {
        guard let route = handles.handle(id) as? HKWorkoutRoute else { return nil }
        if let own = Self.timeZone(in: route.metadata) { return own }
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForSamples(withStart: route.startDate, end: route.endDate),
            HKQuery.predicateForObjects(from: route.sourceRevision.source)
        ])
        let once = ResumeOnce<TimeZone?>()
        let query = HKSampleQuery(
            sampleType: HKObjectType.workoutType(), predicate: predicate, limit: HKObjectQueryNoLimit, sortDescriptors: nil
        ) { _, samples, error in
            if let error {
                let mapped = Self.map(error)
                return once.resume(mapped == .storeInaccessible ? .failure(mapped) : .success(nil))
            }
            once.resume(.success((samples ?? []).lazy.compactMap { Self.timeZone(in: $0.metadata) }.first))
        }
        return try await run(query, once)
    }

    private static func timeZone(in metadata: [String: Any]?) -> TimeZone? {
        (metadata?[HKMetadataKeyTimeZone] as? String).flatMap(TimeZone.init(identifier:))
    }

    /// Executes `query` and returns what its handler passes to `once`. A cancel stops the query and
    /// ends the read at once; a cancel that comes first means the query is never executed.
    private func run<T: Sendable>(_ query: HKQuery, _ once: ResumeOnce<T>) async throws -> T {
        let store = store
        let gate = QueryGate(start: { store.execute(query) }, stop: { store.stop(query) })
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                once.attach(continuation)
                gate.execute()
            }
        } onCancel: {
            gate.cancel()
            once.resume(.failure(CancellationError()))
        }
    }

    public func setDeliveryErrorHandler(_ handler: @escaping @Sendable (_ error: HealthImportError, _ ended: Bool) -> Void) {
        lock.withLock { deliveryFailed = handler }
    }

    /// A locked store is a passing state; any other error ends the observer query, so the next registration makes
    /// a new one.
    private func deliveryStopped(_ error: any Error) {
        let mapped = Self.map(error)
        let ended = mapped != .storeInaccessible
        let handler = lock.withLock { () -> (@Sendable (HealthImportError, Bool) -> Void)? in
            if ended { observerQuery = nil }
            return deliveryFailed
        }
        handler?(mapped, ended)
    }

    public func startBackgroundDelivery(
        onChange: @escaping @Sendable (_ finished: @escaping @Sendable () -> Void) -> Void
    ) async throws {
        let query = HKObserverQuery(sampleType: routeType, predicate: nil) { [weak self] _, completion, error in
            if let error {
                self?.deliveryStopped(error)
                return completion()
            }
            nonisolated(unsafe) let finish = completion
            onChange { finish() }
        }
        let needsObserver = lock.withLock {
            guard observerQuery == nil else { return false }
            observerQuery = query
            return true
        }
        if needsObserver { store.execute(query) }
        try await store.enableBackgroundDelivery(for: routeType, frequency: .immediate)
    }

    public func stopBackgroundDelivery() async throws {
        lock.withLock {
            if let observerQuery { store.stop(observerQuery) }
            self.observerQuery = nil
        }
        handles.reset()
        guard HKHealthStore.isHealthDataAvailable() else { return }
        try await store.disableBackgroundDelivery(for: routeType)
    }

    private static func map(_ error: any Error) -> HealthImportError {
        .reading(error, lockedDomain: HKError.errorDomain, lockedCode: HKError.Code.errorDatabaseInaccessible.rawValue)
    }
}
#endif
