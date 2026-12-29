import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// A Health source whose route reads take a little while, in an order unrelated to the batch order, and
/// that records how many reads ran at the same time.
final class SlowHealth: HealthRouteSource, @unchecked Sendable {
    private let inner: FakeHealth
    private let lock = NSLock()
    private var running = 0
    private(set) var peak = 0

    init(_ inner: FakeHealth) { self.inner = inner }

    func routes(since anchor: Data?) async throws -> HealthRouteBatch { try await inner.routes(since: anchor) }

    func points(ofRoute id: UUID) async throws -> [HealthRoutePoint] {
        lock.withLock {
            running += 1
            peak = max(peak, running)
        }
        defer { lock.withLock { running -= 1 } }
        try await Task.sleep(for: .milliseconds(2 + Int(id.uuid.0 % 7)))
        return try await inner.points(ofRoute: id)
    }

    func startBackgroundDelivery(
        onChange: @escaping @Sendable (_ finished: @escaping @Sendable () -> Void) -> Void
    ) async throws {
        try await inner.startBackgroundDelivery(onChange: onChange)
    }
}

final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [HealthImportProgress] = []
    var all: [HealthImportProgress] { lock.withLock { stored } }
    func add(_ p: HealthImportProgress) { lock.withLock { stored.append(p) } }
}

/// Every stretch of background time, with the number of commits made when it began and when it ended.
final class GrantLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var events: [String] { lock.withLock { stored } }
    private func add(_ event: String) { lock.withLock { stored.append(event) } }

    func backgroundTime(_ sink: FlakyAfterSink) -> @Sendable () async -> @Sendable () async -> Void {
        { @Sendable in
            self.add("begin \(sink.attempts)")
            return { @Sendable in self.add("end \(sink.attempts)") }
        }
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func add() { lock.withLock { value += 1 } }
}

@Suite struct HealthConcurrencyTests {
    static let workouts = 60
    static let pointsPerWorkout = 8

    /// Sixty workouts on sixty days, each in its own place.
    static func savedHealth(ids: [UUID] = (0..<workouts).map { _ in UUID() }) -> (FakeHealth, [UUID]) {
        let health = FakeHealth()
        for (day, id) in ids.enumerated() {
            health.save(id, healthRoute(
                count: pointsPerWorkout, lat: 10 + Double(day) * 0.01,
                start: healthStart.addingTimeInterval(Double(day) * 86_400)))
        }
        return (health, ids)
    }

    struct Outcome {
        var report: HealthImportReport
        var points: [Point]
        var store: PhoneStore
        var source: SlowHealth
        var ids: [UUID]
    }

    static func run(concurrency: Int, progress: ProgressLog? = nil, grants: GrantLog? = nil)
        async throws -> Outcome {
        let store = try PhoneStore.inMemory()
        let (health, ids) = savedHealth()
        let slow = SlowHealth(health)
        let sink = FlakyAfterSink(store.pointSink, failAt: 0)
        let importer = HealthRouteImporter(
            source: slow, state: store, sink: sink, utcOffsetMinutes: { _ in 60 }, concurrency: concurrency,
            backgroundTime: grants?.backgroundTime(sink))
        let report = try await importer.run { progress?.add($0) }
        let points = try await store.pendingPoints().sorted { $0.timestamp < $1.timestamp }
        return Outcome(report: report, points: points, store: store, source: slow, ids: ids)
    }

    @Test func manyWorkoutsImportConcurrentlyWithTheSameResultAsOneAtATime() async throws {
        let progress = ProgressLog()
        let grants = GrantLog()
        let outcome = try await Self.run(concurrency: 6, progress: progress, grants: grants)
        let (report, points, store, slow) = (outcome.report, outcome.points, outcome.store, outcome.source)
        let ids = outcome.ids
        let total = Self.workouts * Self.pointsPerWorkout
        #expect(report.routesSeen == Self.workouts && report.routesImported == Self.workouts)
        #expect(report.pointsRead == total && report.stored == total && report.duplicates == 0 && report.anchorAdvanced)
        #expect(points.count == total && points.allSatisfy { $0.source == .health })
        #expect(points.count { $0.breakBefore } == Self.workouts)
        for id in ids { #expect(try await store.isRouteImported(id)) }
        #expect(slow.peak > 1 && slow.peak <= 6)
        #expect(grants.events == ["begin 0", "end 24", "begin 24", "end 48", "begin 48", "end 60"])

        let steps = progress.all
        #expect(steps.first == HealthImportProgress(done: 0, total: Self.workouts, pointsRead: 0))
        #expect(steps.last == HealthImportProgress(done: Self.workouts, total: Self.workouts, pointsRead: total))
        #expect(steps.map(\.done) == Array(0...Self.workouts))

        let serial = try await Self.run(concurrency: 1)
        #expect(serial.source.peak == 1)
        #expect(serial.report == report)
        #expect(serial.points == points)
    }

    @Test func aStoppedRunResumesWithoutReadingAnImportedWorkoutAgain() async throws {
        let store = try PhoneStore.inMemory()
        let (health, ids) = Self.savedHealth()
        // The store fails once, part-way through: the routes committed before it stay recorded.
        let flaky = FlakyAfterSink(store.pointSink, failAt: 25)
        let grants = GrantLog()
        let first = HealthRouteImporter(
            source: health, state: store, sink: flaky, utcOffsetMinutes: { _ in 60 }, concurrency: 6,
            backgroundTime: grants.backgroundTime(flaky))
        await #expect(throws: HealthImportError.self) { try await first.run() }
        #expect(try await store.healthAnchor() == nil)
        // The failed stretch ends too.
        #expect(grants.events == ["begin 0", "end 24", "begin 24", "end 25"])
        // Reads abandoned by the stopped run can still finish. Model the next
        // launch with the same workout IDs and its own source instrumentation.
        let (resumed, _) = Self.savedHealth(ids: ids)
        var remaining = Set<UUID>()
        for id in ids where try await !store.isRouteImported(id) { remaining.insert(id) }
        let recovery = FlakyAfterSink(store.pointSink, failAt: 0)
        let recoveryGrants = GrantLog()
        let second = HealthRouteImporter(
            source: resumed, state: store, sink: recovery, utcOffsetMinutes: { _ in 60 },
            backgroundTime: recoveryGrants.backgroundTime(recovery))
        let report = try await second.run()
        #expect(recoveryGrants.events == ["begin 0", "end 24", "begin 24", "end 36"])
        #expect(report.routesAlreadyImported == 24 && report.routesImported == Self.workouts - 24)
        #expect(resumed.pointReads.count == Self.workouts - 24)
        #expect(Set(resumed.pointReads) == remaining)
        #expect(try await store.pendingPoints().count == Self.workouts * Self.pointsPerWorkout)
    }
}

/// A sink whose `failAt`th commit throws once (0: none does).
final class FlakyAfterSink: PointSink, @unchecked Sendable {
    private let inner: any PointSink
    private let lock = NSLock()
    private var commits = 0
    private let failAt: Int
    /// Commits asked for, the failed one included.
    var attempts: Int { lock.withLock { commits } }

    init(_ inner: any PointSink, failAt: Int) {
        self.inner = inner
        self.failAt = failAt
    }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        let fail = lock.withLock { () -> Bool in
            commits += 1
            return commits == failAt
        }
        if fail { throw HealthImportError.readFailed("simulated crash") }
        return try await inner.commit(points, origin: origin, endOfStream: endOfStream)
    }

    func ackedSeq(installID: UUID) async throws -> Int { try await inner.ackedSeq(installID: installID) }
}
