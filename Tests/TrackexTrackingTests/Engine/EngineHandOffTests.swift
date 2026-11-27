import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexTracking

/// #143: what the engine accepted survives a process exit at any point before the store confirms it.
@MainActor
@Suite struct EngineHandOffTests {
    @Test func commitsThatFailedAreReplayedInOrderByTheNextProcess() async {
        let state = MemoryEngineState()
        let first = EngineRig(ScriptedLocationSource([
            Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 40), Fix.event(at: 20, north: 80)
        ]), state: state)
        first.sink.failures.withLock { $0 = .max }
        _ = await first.run()
        #expect(first.sink.commits.isEmpty)

        // The process ends; the next one starts with the same durable state and a working store.
        let second = EngineRig(ScriptedLocationSource([Fix.event(at: 100, north: 500)]), state: state)
        _ = await second.run(launch: .location)
        #expect(second.sink.points.map(\.timestamp) == [0, 10, 20, 100].map(Fix.time), "replayed first, in order")
        #expect(second.sink.commits.prefix(4).map(\.endOfStream) == [false, false, false, true],
                "the first process's end of stream still ends its stream")
        #expect(state.load()?.pending == nil, "nothing is left once the store has it")
        #expect(second.diagnostics.states().contains("replayed"))
    }

    @Test func aStayCheckpointAndItsMarkerRecoverTogether() async {
        let state = MemoryEngineState()
        // The process ends while the arrived marker's commit is in flight: the state at that moment is what
        // the next launch finds.
        let atExit = MemoryEngineState()
        let sink = InterruptingSink { points, _ in
            if points.contains(where: { $0.event == .arrived }) { atExit.save(state.load() ?? EngineSnapshot()) }
        }
        let first = EngineRig(ScriptedLocationSource([
            Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 40), .stationary(true)
        ]), state: state, sink: sink)
        _ = await first.run()
        #expect(atExit.load()?.stay != nil, "the stay checkpoint was saved")

        let second = EngineRig(ScriptedLocationSource([
            Fix.event(at: 4000, north: 45), .stationary(false), Fix.event(at: 5000, north: 300)
        ]), state: atExit)
        _ = await second.run(launch: .location)
        let events = second.sink.points.filter { $0.timestamp > Fix.time(10) }.map(\.event)
        #expect(events == [.arrived, .left, nil], "the marker the checkpoint stands for is stored, once")
        #expect(atExit.load()?.pending == nil)
    }

    @Test func aCommitTheStoreKeptBeforeTheExitIsReplayedWithTheSameKeys() async {
        let state = MemoryEngineState()
        let atExit = MemoryEngineState()
        // The store commits, then the process ends before the engine hears back.
        let sink = InterruptingSink(after: { points, _ in
            if points.first?.timestamp == Fix.time(10) { atExit.save(state.load() ?? EngineSnapshot()) }
        })
        let first = EngineRig(ScriptedLocationSource([Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 40)]),
                              state: state, sink: sink)
        _ = await first.run()

        let second = EngineRig(ScriptedLocationSource([]), state: atExit)
        _ = await second.run(launch: .location)
        let replayed = second.sink.points
        #expect(replayed.map(\.timestamp) == [Fix.time(10)])
        #expect(replayed.map(\.source) == [.phone], "the store's idempotency key (time, source) drops the repeat")
        #expect(atExit.load()?.pending == nil)
    }

    @Test func theJournalKeepsNoInteriorFixAndTheReplayUsesTheCurrentZones() async throws {
        let home = Fix.zone(north: 1000, radius: 100)
        let state = MemoryEngineState()
        let first = EngineRig(ScriptedLocationSource([
            Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 40), Fix.event(at: 400, north: 1000)
        ]), zones: [home], state: state)
        first.sink.failures.withLock { $0 = .max }
        first.engine.start(launch: .user)
        await first.settle { first.source.isWaiting }
        first.engine.stop()
        await first.engine.finished()
        let pending = try #require(state.load()?.pending).flatMap(\.points)
        #expect(pending.map(\.timestamp) == [0, 10].map(Fix.time))
        #expect(!pending.contains { ZoneSet(circles: [home]).contains($0) })

        // A zone added before the relaunch covers the fix at 40 m: the store applies it to the replay.
        let second = EngineRig(ScriptedLocationSource([]), zones: [home, Fix.zone(north: 40, radius: 20)], state: state)
        _ = await second.run(launch: .location)
        #expect(second.sink.points.map(\.timestamp) == [0, 10].map(Fix.time))
        #expect(!second.sink.stored.contains { $0.timestamp == Fix.time(10) })
    }

    @Test func aSnapshotSavedBeforeTheJournalStillLoads() throws {
        let old = #"{"bootTime":1799000000}"#
        let snapshot = try JSONDecoder().decode(EngineSnapshot.self, from: Data(old.utf8))
        #expect(snapshot.bootTime == Fix.bootTime)
        #expect(snapshot.pending == nil)
    }
}

/// A `RecordingPointSink` with hooks around each commit, to stand for a process exit at that moment.
final class InterruptingSink: PointSink {
    typealias Hook = @Sendable ([Point], Bool) -> Void
    let inner = RecordingPointSink()
    let before: Hook?
    let after: Hook?

    init(before: Hook? = nil, after: Hook? = nil) {
        self.before = before
        self.after = after
    }

    convenience init(_ before: @escaping Hook) { self.init(before: before) }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        before?(points, endOfStream)
        let receipt = try await inner.commit(points, origin: origin, endOfStream: endOfStream)
        after?(points, endOfStream)
        return receipt
    }

    func ackedSeq(installID: UUID) async throws -> Int { 0 }
}
