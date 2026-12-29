import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// Review round 2 of #143: the journal is a file the engine knows was written, and a store it cannot read yet is
/// never written over.
@MainActor
@Suite struct EngineStateFileTests {
    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("trackex-engine-state-\(UUID().uuidString)")
    }

    private let snapshot = EngineSnapshot(bootTime: 42, pending: [PendingCommit(
        id: 3, points: [TrackingPipeline.point(from: Fix.sample(at: 5, north: 0))], endOfStream: false)])

    @Test func theFileRoundTripsAndTellsMissingFromUnreadable() throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("engine-state.json")
        let store = FileEngineStateStore(url: url)
        #expect(try store.load() == nil, "missing")
        try store.save(snapshot)
        #expect(try FileEngineStateStore(url: url).load() == snapshot)

        // Present but unreadable (a directory stands for a protected file before first unlock): load throws.
        let blocked = root.appendingPathComponent("blocked.json")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        #expect(throws: (any Error).self) { _ = try FileEngineStateStore(url: blocked).load() }
    }

    /// A file written before the stay kept its last sighting has no key for it and is still read, not set aside.
    @Test func aStaySavedWithoutALastSightingIsStillRead() throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("engine-state.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let old = #"""
        {"bootTime":42,"stay":{"latitude":10,"longitude":20,"horizontalAccuracy":5,"utcOffsetMinutes":60,
        "arrivedAt":0}}
        """#
        try Data(old.utf8).write(to: url)
        let stay = try #require(try FileEngineStateStore(url: url).load()?.stay)
        #expect(stay.arrivedAt == Date(timeIntervalSinceReferenceDate: 0))
        #expect(stay.lastSeenAt == nil)
    }

    @Test func aDamagedFileIsSetAsideAndTheLegacyStoreMigratesOnce() throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("engine-state.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        #expect(try FileEngineStateStore(url: url).load() == nil)
        let aside = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(aside.contains { $0.hasPrefix("engine-state.json.damaged-") }, "the damaged copy is kept")

        let suite = "trackex-engine-state-file-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = UserDefaultsEngineStateStore(defaults: defaults)
        try legacy.save(snapshot)
        let store = FileEngineStateStore(url: url, legacy: legacy)
        #expect(try store.load() == snapshot, "read from the old store until the file exists")
        try store.save(snapshot)
        #expect(try legacy.load() == nil, "cleared once the file holds it")
        #expect(try store.load() == snapshot)
    }

    /// A store unreadable at launch (before first unlock) that becomes readable: the previous process's journal is
    /// neither overwritten nor lost, and its commits go first.
    @Test func aJournalUnreadableAtLaunchIsRecoveredNotOverwritten() async throws {
        let earlier = PendingCommit(id: 7, points: [TrackingPipeline.point(from: Fix.sample(at: -100, north: -500))],
                                    endOfStream: true)
        let state = MemoryEngineState(EngineSnapshot(bootTime: Fix.bootTime, pending: [earlier]), locked: true)
        let rig = EngineRig(ScriptedLocationSource([Fix.event(at: 0, north: 0)]), state: state)
        state.unlock()
        _ = await rig.run(launch: .location)
        #expect(rig.sink.points.first?.timestamp == Fix.time(-100), "the earlier commit is replayed first")
        #expect(rig.sink.points.contains { $0.timestamp == Fix.time(0) })
    }

    @Test func aStoreLockedAcrossTheLaunchIsNotWrittenUntilItIsRead() async throws {
        let earlier = PendingCommit(id: 9, points: [TrackingPipeline.point(from: Fix.sample(at: -100, north: -500))],
                                    endOfStream: true)
        let state = MemoryEngineState(EngineSnapshot(bootTime: Fix.bootTime, pending: [earlier]), locked: true)
        let source = ScriptedLocationSource(segments: [[Fix.event(at: 0, north: 0)], [Fix.event(at: 100, north: 500)]])
        let rig = EngineRig(source, state: state)
        rig.engine.start(launch: .location)
        await rig.settle { rig.sink.points.count >= 1 }
        #expect(rig.sink.points.map(\.timestamp) == [Fix.time(0)], "recorded although the state is still locked")
        rig.engine.stop()
        await rig.engine.finished()
        #expect(state.writesWhileLocked == 0, "nothing written over a journal not yet read")
        #expect(rig.diagnostics.states().contains("journal_unreadable"))

        state.unlock()
        _ = await rig.run(launch: .user)
        #expect(state.stored?.pending == nil, "the earlier commit was recovered and stored")
        #expect(rig.sink.points.map(\.timestamp).contains(Fix.time(-100)))
    }

    @Test func aFailedSaveIsLoggedAndTheCommitStillGoesToTheStore() async {
        let sink = RecordingPointSink(), diagnostics = RecordingDiagnostics()
        let engine = PhoneTrackingEngine(
            source: ScriptedLocationSource([Fix.event(at: 0, north: 0)]), sink: sink, zones: ScriptedZones(),
            diagnostics: diagnostics, state: FailingEngineState(), bootTime: { Fix.bootTime }, now: { Fix.start })
        engine.start(launch: .user)
        await engine.finished()
        #expect(sink.points.map(\.timestamp) == [Fix.time(0)])
        #expect(diagnostics.states().filter { $0 == "journal_save_failed" }.count == 1, "logged once per outage")
    }
}

/// A store whose every write fails.
final class FailingEngineState: EngineStateStoring {
    struct Failed: Error {}
    func load() throws -> EngineSnapshot? { nil }
    func save(_ snapshot: EngineSnapshot) throws { throw Failed() }
}
