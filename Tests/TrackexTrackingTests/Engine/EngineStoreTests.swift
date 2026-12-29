import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexTracking

/// #143 on the real store: a process that ends around a commit loses no accepted point and doubles none, and a replay
/// passes through the zones as they are then. What is asserted is what the database holds.
@MainActor
@Suite struct EngineStoreTests {
    /// The store's sink up to the moment the process ends at the commit holding `last`: before the store has it, or
    /// after, when only the engine never hears back. `atExit` is the engine's state file at that moment.
    private final class EndingSink: PointSink {
        let base: any PointSink
        let last: Date
        let storesLast: Bool
        let state: MemoryEngineState
        let atExit: MemoryEngineState
        let ended = Flag()

        init(base: any PointSink, last: Date, storesLast: Bool, state: MemoryEngineState, atExit: MemoryEngineState) {
            (self.base, self.last, self.storesLast, self.state, self.atExit) = (base, last, storesLast, state, atExit)
        }

        func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
            guard !ended.isSet else { throw ScriptedFailure() }
            guard points.contains(where: { $0.timestamp == last }) else {
                return try await base.commit(points, origin: origin, endOfStream: endOfStream)
            }
            if storesLast { _ = try await base.commit(points, origin: origin, endOfStream: endOfStream) }
            if let snapshot = state.stored { atExit.save(snapshot) }
            ended.set()
            throw ScriptedFailure()
        }

        func ackedSeq(installID: UUID) async throws -> Int { 0 }
    }

    private final class TemporaryStore {
        let directory: URL
        let store: PhoneStore

        init() throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("trackex-engine-store-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            store = try PhoneStore(path: directory.appendingPathComponent("trackex.sqlite").path)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }
    }

    /// Runs one process to the end of its scripted stream.
    private func run(
        _ events: [LocationEvent], store: PhoneStore, state: MemoryEngineState, sink: (any PointSink)? = nil,
        launch: LaunchReason
    ) async {
        let engine = PhoneTrackingEngine(
            source: ScriptedLocationSource(events), sink: sink ?? store.pointSink, zones: store.zoneStore,
            diagnostics: RecordingDiagnostics(), state: state, bootTime: { Fix.bootTime }, now: { Fix.start })
        engine.start(launch: launch)
        await engine.finished()
    }

    /// Records two fixes; the process ends at the commit of the second. Returns the state the next launch finds.
    private func runUntilExit(storesLast: Bool, second: LocationEvent, store: PhoneStore) async -> MemoryEngineState {
        let state = MemoryEngineState(), atExit = MemoryEngineState()
        let sink = EndingSink(
            base: store.pointSink, last: Fix.time(10), storesLast: storesLast, state: state, atExit: atExit)
        await run([Fix.event(at: 0, north: 0), second], store: store, state: state, sink: sink, launch: .user)
        #expect(sink.ended.isSet)
        return atExit
    }

    @Test(arguments: [true, false])
    func aProcessThatEndsAroundACommitLosesAndDoublesNothing(storesLast: Bool) async throws {
        let temporary = try TemporaryStore(), store = temporary.store
        let atExit = await runUntilExit(storesLast: storesLast, second: Fix.event(at: 10, north: 40), store: store)
        #expect(atExit.stored?.pending?.flatMap(\.points).map(\.timestamp) == [Fix.time(10)])

        await run([Fix.event(at: 100, north: 500)], store: store, state: atExit, launch: .location)
        let stored = try await store.pendingPoints()
        #expect(stored.map(\.timestamp) == [0, 10, 100].map(Fix.time), "each once, in order")
        #expect(stored.allSatisfy { !$0.synthetic })
        #expect(atExit.stored?.pending == nil)
        withExtendedLifetime(temporary) {}
    }

    /// The unconfirmed fix lies in the zone, and the next one far beyond it. Without the replay the route from 0 to
    /// 100 s would still cross the zone, but would reach it only at 20 s.
    @Test(arguments: [true, false])
    func aReplayPassesThroughAZoneAddedAfterTheExit(zoneAdded: Bool) async throws {
        let temporary = try TemporaryStore(), store = temporary.store
        let atExit = await runUntilExit(storesLast: false, second: Fix.event(at: 10, north: 300), store: store)
        #expect(atExit.stored?.pending?.flatMap(\.points).map(\.timestamp) == [Fix.time(10)])
        let zone = Fix.zone(north: 300, radius: 100)
        if zoneAdded { try await store.zoneStore.save(Zone(id: UUID(), name: "zone", circle: zone)) }

        await run([Fix.event(at: 100, north: 1000)], store: store, state: atExit, launch: .location)
        let stored = try await store.pendingPoints()
        defer { withExtendedLifetime(temporary) {} }
        guard zoneAdded else {
            #expect(stored.map(\.timestamp) == [0, 10, 100].map(Fix.time), "without a zone, each once and in order")
            #expect(stored.allSatisfy { !$0.synthetic && !$0.breakBefore })
            return
        }
        #expect(!stored.contains { ZoneSet(circles: [zone]).contains($0) })
        try #require(stored.map(\.synthetic) == [false, true, true, false], "the zone's edge going in and coming out")
        #expect(stored.filter { !$0.synthetic }.map(\.timestamp) == [0, 100].map(Fix.time))
        #expect(stored[1].timestamp > Fix.time(0) && stored[1].timestamp < Fix.time(10), "on the way to the replayed fix")
        #expect(stored[2].timestamp > Fix.time(10) && stored[2].timestamp < Fix.time(100))
        #expect(stored.map(\.breakBefore) == [false, false, true, false], "the route is interrupted where the zone lies")
    }
}
