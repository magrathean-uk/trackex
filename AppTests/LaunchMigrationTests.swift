import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexStore
import TrackexTracking
@testable import Trackex

/// The store opens off the main actor (a long migration after an update), and what Core Location delivers on a
/// location relaunch meanwhile is held and then stored through the engine.
@MainActor
@Suite struct LaunchMigrationTests {
    struct Stop: Error {}

    static func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trackex-launch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Waits on the main actor, without blocking it, until `condition` holds or `limit` passes.
    static func eventually(within limit: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: limit)
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    @Test func buildReturnsWhileASlowMigrationRunsAndAssemblesOnceItCompletes() async throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("trackex.sqlite").path
        let gate = MigrationGate()
        let assembled = Mutex(false)
        let opens = Mutex(0)
        let launcher = ShellLauncher(
            openStore: { migrating in
                opens.withLock { $0 += 1 }
                migrating()
                return try PhoneStore(path: path, migrationCommit: { _ in gate.holdFirst() })
            },
            assemble: { _ in
                assembled.withLock { $0 = true }
                throw Stop()
            })

        launcher.build()
        // build() returned on the main actor while the migration is held inside its transaction.
        #expect(launcher.model == nil)
        #expect(launcher.opening != nil)
        #expect(await Self.eventually { gate.isHeld })
        #expect(await Self.eventually { launcher.updatingHistory }, "the window says it is updating the history")
        #expect(!assembled.withLock { $0 })
        launcher.build()
        #expect(gate.holds == 1, "a second build while the open runs starts no other open")

        gate.release()
        // The build asked for meanwhile runs once the first attempt failed, then the launcher settles.
        while let opening = launcher.opening { await opening.value }
        #expect(assembled.withLock { $0 }, "the model is assembled once the migration completed")
        #expect(opens.withLock { $0 } == 2, "the build asked for during the open ran once, after it")
        #expect(!launcher.updatingHistory)
        #expect(launcher.openFailure != nil, "an assembly failure takes the existing failed path and its retry")
        #expect(launcher.opening == nil)
    }

    @Test func aStoreThatCannotOpenTakesTheFailedPathAndATryAgainOpensAgain() async throws {
        let attempts = Mutex(0)
        let launcher = ShellLauncher(
            openStore: { _ in
                attempts.withLock { $0 += 1 }
                throw Stop()
            },
            assemble: { _ in throw Stop() })
        launcher.build()
        await launcher.opening?.value
        #expect(launcher.openFailure != nil)
        #expect(!launcher.updatingHistory)
        launcher.tryAgain()
        await launcher.opening?.value
        #expect(attempts.withLock { $0 } == 2)
    }

    @Test func fixesHeldWhileTheStoreOpensAreStoredOnceItIs() async throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = EarlySource()
        let capture = EarlyLocationCapture(source: source)
        let fixes = (0..<30).map { EarlySource.fix(at: TimeInterval($0), north: Double($0) * 15) }
        for fix in fixes { source.push(.sample(fix)) }
        #expect(await Self.eventually { capture.heldCount == fixes.count })

        // The store is open now: the engine is built over it and starts as the launch does.
        let store = try PhoneStore.inMemory()
        let sink = CountingSink(base: store.pointSink)
        let engine = PhoneTrackingEngine(
            source: EarlyCaptureLocationSource(base: source, capture: capture), sink: sink, zones: store.zoneStore,
            diagnostics: SilentLog(), state: FileEngineStateStore(url: directory.appendingPathComponent("engine.json")))
        engine.start(launch: .location)
        #expect(source.sessionsBegun == 1, "the engine took the sessions begun at launch")
        #expect(source.subscriptions == 1, "the engine took the stream opened at launch")
        #expect(capture.release() == 0, "nothing held is discarded once the engine adopted the capture")

        let later = EarlySource.fix(at: 40, north: 600)
        source.push(.sample(later))
        // The stream ends on its own, so the pipeline hands over what it still holds.
        source.finish()
        #expect(await Self.eventually { sink.timestamps.contains(later.timestamp) })
        engine.stop()
        await engine.finished()
        let stored = sink.timestamps
        let held = Set(fixes.map(\.timestamp))
        #expect(stored.contains { held.contains($0) }, "fixes held before the store opened are stored")
        #expect(stored.allSatisfy { held.contains($0) || $0 == later.timestamp })
        #expect(stored == stored.sorted(), "held fixes come first, in order, then the live ones")
        #expect(try await !store.holdsNothingRecorded())
    }

    @Test func theHoldIsBoundedAndKeepsTheNewest() async throws {
        let source = EarlySource()
        let capture = EarlyLocationCapture(source: source, capacity: 3)
        let fixes = (0..<5).map { EarlySource.fix(at: TimeInterval($0), north: Double($0) * 15) }
        for fix in fixes { source.push(.sample(fix)) }
        #expect(await Self.eventually { capture.overflow == 2 })
        #expect(capture.heldCount == 3)
        let subscription = try #require(capture.adoptStream { source.updates() })
        #expect(capture.adoptStream { source.updates() } == nil, "the stream is adopted once")
        source.finish()
        var delivered: [Date] = subscription.replay.compactMap {
            if case .sample(let fix) = $0.event { fix.timestamp } else { nil }
        }
        for await event in subscription.stream {
            if case .sample(let fix) = event { delivered.append(fix.timestamp) }
        }
        #expect(delivered == fixes.suffix(3).map(\.timestamp))
        let arrivals = subscription.replay.map(\.receivedAt)
        #expect(arrivals == arrivals.sorted(), "held events keep the order and times they arrived in")
    }

    @Test func anEarlyStreamThatEndedBeforeTheHandOverGivesTheEngineANewStream() async throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = EarlySource()
        let capture = EarlyLocationCapture(source: source)
        let first = EarlySource.fix(at: 0, north: 0)
        source.push(.sample(first))
        // Core Location gives up its restarts while the store opens: the early stream ends.
        source.finish()
        #expect(await Self.eventually { capture.streamEnded })

        let store = try PhoneStore.inMemory()
        let sink = CountingSink(base: store.pointSink)
        let engine = PhoneTrackingEngine(
            source: EarlyCaptureLocationSource(base: source, capture: capture), sink: sink, zones: store.zoneStore,
            diagnostics: SilentLog(), state: FileEngineStateStore(url: directory.appendingPathComponent("engine.json")))
        engine.start(launch: .user)
        #expect(source.subscriptions == 2, "the hand-over opened a new Core Location stream")
        let fixes = (1..<6).map { EarlySource.fix(at: TimeInterval($0 * 10), north: Double($0) * 150) }
        for fix in fixes { source.pushLive(.sample(fix)) }
        source.finishLive()
        #expect(await Self.eventually { sink.timestamps.contains(fixes[3].timestamp) }, "recording carries on")
        engine.stop()
        await engine.finished()
    }

    @Test func everyLaunchWithLocationAnsweredCapturesUnlessSampleDataIsOn() {
        for authorization in [LocationAuthorization.always, .whenInUse, .reducedAccuracy] {
            #expect(LaunchLocation.captures(authorization: authorization, sampleData: false))
            #expect(!LaunchLocation.captures(authorization: authorization, sampleData: true))
        }
        for authorization in [LocationAuthorization.notDetermined, .denied] {
            #expect(!LaunchLocation.captures(authorization: authorization, sampleData: false))
        }
    }

    @Test func aCaptureWithoutAlwaysLeavesTheSessionsToTheEngine() {
        let source = EarlySource()
        let capture = EarlyLocationCapture(source: source, sessions: false)
        #expect(source.sessionsBegun == 0, "no Always session is asked for at launch")
        #expect(source.subscriptions == 1)
        capture.release()
    }

    @Test func aBuildAskedForWhileTheOpenRunsOpensAgainOnceItFails() async throws {
        let gate = MigrationGate()
        let attempts = Mutex(0)
        let launcher = ShellLauncher(
            openStore: { _ in
                attempts.withLock { $0 += 1 }
                gate.holdFirst()
                throw Stop()
            },
            assemble: { _ in throw Stop() })
        launcher.build()
        #expect(await Self.eventually { gate.isHeld })
        // The first unlock arrives while the open is about to fail.
        launcher.build()
        #expect(attempts.withLock { $0 } == 1, "no second open while one runs")
        gate.release()
        #expect(await Self.eventually { attempts.withLock { $0 } == 2 }, "the retry runs once the open failed")
        await launcher.opening?.value
        #expect(launcher.openFailure != nil)
        #expect(attempts.withLock { $0 } == 2, "one retry, not a loop")
    }

    @Test func aLaunchThatStartsNoRecordingDiscardsTheHoldAndEndsTheSessions() async throws {
        let source = EarlySource()
        let capture = EarlyLocationCapture(source: source)
        source.push(.sample(EarlySource.fix(at: 0, north: 0)))
        source.push(.sample(EarlySource.fix(at: 1, north: 15)))
        #expect(await Self.eventually { capture.heldCount == 2 })
        #expect(capture.release() == 2)
        #expect(source.invalidated == 1)
        #expect(source.producingFinished)
        #expect(capture.adoptStream { source.updates() } == nil, "a later recording opens its own stream")
    }
}

/// Holds the first migration commit until released.
final class MigrationGate: Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let state = Mutex((held: false, holds: 0))

    var isHeld: Bool { state.withLock { $0.held } }
    var holds: Int { state.withLock { $0.holds } }

    func holdFirst() {
        let first = state.withLock { state -> Bool in
            state.holds += 1
            guard !state.held else { return false }
            state.held = true
            return true
        }
        if first { semaphore.wait() }
    }

    func release() { semaphore.signal() }
}

/// A location source whose first stream the test feeds; later streams stay open, silent, until finished.
final class EarlySource: LocationSampleSource {
    private struct State {
        var sessions = 0
        var invalidated = 0
        var subscriptions = 0
        var finished = false
    }

    private let state = Mutex(State())
    private let first = AsyncStream.makeStream(of: LocationEvent.self)
    private let later = Mutex<[AsyncStream<LocationEvent>.Continuation]>([])

    var sessionsBegun: Int { state.withLock { $0.sessions } }
    var invalidated: Int { state.withLock { $0.invalidated } }
    var subscriptions: Int { state.withLock { $0.subscriptions } }
    var producingFinished: Bool { state.withLock { $0.finished } }

    /// Synthetic fixes along a meridian; no real places.
    static func fix(at seconds: TimeInterval, north metres: Double) -> LocationSample {
        LocationSample(
            timestamp: Date(timeIntervalSince1970: 1_800_000_000 + seconds), utcOffsetMinutes: 0,
            latitude: 10 + metres / 111_195, longitude: 20, altitude: 100, horizontalAccuracy: 5, speed: 15, course: 0)
    }

    func push(_ event: LocationEvent) { first.continuation.yield(event) }
    func finish() { first.continuation.finish() }
    /// Feeds the newest later stream.
    func pushLive(_ event: LocationEvent) { later.withLock { $0.last }?.yield(event) }
    func finishLive() { later.withLock { $0.last }?.finish() }

    func authorization() -> LocationAuthorization { .always }

    @MainActor
    func beginSessions() -> any LocationSessionHandle {
        state.withLock { $0.sessions += 1 }
        return Sessions { [weak self] in self?.state.withLock { $0.invalidated += 1 } }
    }

    func updates() -> LocationSubscription {
        let number = state.withLock { state -> Int in
            state.subscriptions += 1
            return state.subscriptions
        }
        if number == 1 {
            let continuation = first.continuation
            return LocationSubscription(stream: first.stream, finishProducing: { [weak self] in
                self?.state.withLock { $0.finished = true }
                continuation.finish()
            })
        }
        let (stream, continuation) = AsyncStream.makeStream(of: LocationEvent.self)
        later.withLock { $0.append(continuation) }
        return LocationSubscription(stream: stream, finishProducing: { continuation.finish() })
    }

    func waitUntilOutside(_ zones: [ZoneCircle]) async throws {
        try await Task.sleep(for: .seconds(3600))
    }

    @MainActor
    final class Sessions: LocationSessionHandle {
        private var ending: (() -> Void)?
        init(_ ending: @escaping () -> Void) { self.ending = ending }

        func invalidate() {
            ending?()
            ending = nil
        }
    }
}

/// Passes every commit to the store and keeps the committed fixes' times.
final class CountingSink: PointSink {
    let base: any PointSink
    private let committed = Mutex<[Date]>([])

    init(base: any PointSink) { self.base = base }

    var timestamps: [Date] { committed.withLock { $0 } }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        let receipt = try await base.commit(points, origin: origin, endOfStream: endOfStream)
        let fixes = points.filter { !$0.synthetic && $0.event == nil }.map(\.timestamp)
        committed.withLock { $0.append(contentsOf: fixes) }
        return receipt
    }

    func ackedSeq(installID: UUID) async throws -> Int { try await base.ackedSeq(installID: installID) }

    func raiseFloor(installID: UUID, ackedThrough: Int) async throws -> PointSinkReceipt {
        try await base.raiseFloor(installID: installID, ackedThrough: ackedThrough)
    }
}

struct SilentLog: DiagnosticsLog {
    func record(_ event: DiagnosticsEvent) {}
}
