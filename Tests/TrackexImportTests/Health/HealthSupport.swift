import Foundation
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// A fake Health store: routes saved over time, an anchor that is the count of routes seen, and a lock switch.
final class FakeHealth: HealthRouteSource, @unchecked Sendable {
    private let lock = NSLock()
    private let failFirstRegistration: Bool
    private var saved: [(id: UUID, points: [HealthRoutePoint])] = []
    private var locked = false
    private var unreadable: Set<UUID> = []
    private var zones: [UUID: TimeZone] = [:]
    private(set) var pointReads: [UUID] = []
    /// How many anchored queries were made.
    private(set) var routeQueries = 0
    private(set) var deliveryHandler: (@Sendable (@escaping @Sendable () -> Void) -> Void)?
    private(set) var deliveryErrorHandler: (@Sendable (HealthImportError, Bool) -> Void)?
    private(set) var registrations = 0
    /// When set, registration opens `entered` and waits for `release` (first-time setup still running).
    var registrationHold: (entered: Latch, release: Latch)?

    init(failFirstRegistration: Bool = false) {
        self.failFirstRegistration = failFirstRegistration
    }

    func save(_ id: UUID, _ points: [HealthRoutePoint]) { lock.withLock { saved.append((id, points)) } }
    func setLocked(_ value: Bool) { lock.withLock { locked = value } }
    /// Every read of these routes fails, as for one damaged route in Health.
    func setUnreadable(_ ids: Set<UUID>) { lock.withLock { unreadable = ids } }
    func setTimeZone(_ zone: TimeZone, of id: UUID) { lock.withLock { zones[id] = zone } }
    func timeZone(ofRoute id: UUID) async throws -> TimeZone? { lock.withLock { zones[id] } }

    func routes(since anchor: Data?) async throws -> HealthRouteBatch {
        try lock.withLock {
            routeQueries += 1
            if locked { throw HealthImportError.storeInaccessible }
            let seen = anchor.flatMap { String(data: $0, encoding: .utf8) }.flatMap(Int.init) ?? 0
            return HealthRouteBatch(
                routeIDs: saved.dropFirst(seen).map(\.id), newAnchor: Data(String(saved.count).utf8))
        }
    }

    func points(ofRoute id: UUID) async throws -> [HealthRoutePoint] {
        try lock.withLock {
            if locked { throw HealthImportError.storeInaccessible }
            pointReads.append(id)
            // As the real source: only a route its query returned can be read.
            guard !unreadable.contains(id), let route = saved.first(where: { $0.id == id }) else {
                throw HealthImportError.readFailed("route \(id)")
            }
            return route.points
        }
    }

    func setDeliveryErrorHandler(_ handler: @escaping @Sendable (_ error: HealthImportError, _ ended: Bool) -> Void) {
        lock.withLock { deliveryErrorHandler = handler }
    }

    func startBackgroundDelivery(
        onChange: @escaping @Sendable (_ finished: @escaping @Sendable () -> Void) -> Void
    ) async throws {
        let hold = try lock.withLock { () -> (entered: Latch, release: Latch)? in
            registrations += 1
            if failFirstRegistration, registrations == 1 { throw HealthImportError.storeInaccessible }
            deliveryHandler = onChange
            return registrationHold
        }
        if let hold {
            hold.entered.open()
            await hold.release.wait()
        }
    }
}

/// A sink that fails a set number of commits first (a crash between reading and committing).
final class FlakySink: PointSink, @unchecked Sendable {
    private let inner: any PointSink
    private let lock = NSLock()
    private var failures: Int

    init(_ inner: any PointSink, failFirst: Int) {
        self.inner = inner
        failures = failFirst
    }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        let fail = lock.withLock { () -> Bool in
            defer { failures = max(0, failures - 1) }
            return failures > 0
        }
        if fail { throw HealthImportError.readFailed("simulated crash") }
        return try await inner.commit(points, origin: origin, endOfStream: endOfStream)
    }

    func ackedSeq(installID: UUID) async throws -> Int { try await inner.ackedSeq(installID: installID) }
}

final class RecordingLog: DiagnosticsLog, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [DiagnosticsEvent] = []
    var events: [DiagnosticsEvent] { lock.withLock { stored } }
    func record(_ event: DiagnosticsEvent) { lock.withLock { stored.append(event) } }
}

let healthStart = Date(timeIntervalSince1970: 1_800_000_000)

/// A walk of `count` points, 10 s apart, heading east from `lat`, `lon`.
func healthRoute(count: Int = 6, lat: Double = 20, lon: Double = 40, start: Date = healthStart) -> [HealthRoutePoint] {
    (0..<count).map { i in
        HealthRoutePoint(
            timestamp: start.addingTimeInterval(Double(i) * 10), latitude: lat, longitude: lon + Double(i) * 0.0001,
            altitude: 12, horizontalAccuracy: 5, speed: 2, course: 90)
    }
}

func makeImporter(
    _ health: any HealthRouteSource, _ store: PhoneStore, sink: (any PointSink)? = nil
) -> HealthRouteImporter {
    HealthRouteImporter(source: health, state: store, sink: sink ?? store.pointSink, utcOffsetMinutes: { _ in 60 })
}

/// A one-shot gate: `wait()` returns once `open()` has been called, at once if it already has. Not
/// cancellable, like a HealthKit query that ignores task cancellation.
final class Latch: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            isOpen = true
            defer { waiters = [] }
            return waiters
        }
        waiting.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let now = lock.withLock { () -> Bool in
                if isOpen { return true }
                waiters.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }
}
