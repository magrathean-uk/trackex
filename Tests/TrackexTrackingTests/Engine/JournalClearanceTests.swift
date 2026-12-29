import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexTracking

/// #164: the saved journal and stay hold no position whose accuracy reaches into a zone, and the break this leaves
/// is kept. Every zone here stops short of the position it withholds.
@MainActor
@Suite struct JournalClearanceTests {
    private let track = [Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 40), Fix.event(at: 20, north: 100)]

    private func engine(
        _ events: [LocationEvent], sink: RecordingPointSink, zones: LiveZones, state: MemoryEngineState
    ) -> PhoneTrackingEngine {
        PhoneTrackingEngine(
            source: ScriptedLocationSource(events, holdsOpen: true), sink: sink, zones: zones,
            diagnostics: RecordingDiagnostics(), state: state, bootTime: { Fix.bootTime }, now: { Fix.start })
    }

    private func pending(_ state: MemoryEngineState) -> [Point] { (state.stored?.pending ?? []).flatMap(\.points) }

    @Test func aPendingFixThatMayBeInsideLeavesABreak() async {
        let state = MemoryEngineState(), zones = LiveZones(), sink = RecordingPointSink()
        sink.failures.withLock { $0 = .max }
        let engine = engine(track, sink: sink, zones: zones, state: state)
        engine.start(launch: .user)
        await settle("three pending") { pending(state).count == 3 }

        // 3 m beyond the middle fix, whose accuracy is 5 m.
        zones.set([Fix.zone(north: 63, radius: 20)])
        await settle("scrubbed") { pending(state).count == 2 }
        #expect(pending(state).map(\.timestamp) == [0, 20].map(Fix.time))
        #expect(pending(state).map(\.breakBefore) == [false, true])
        #expect(state.stored?.breakOwed == nil)
        engine.stop()
    }

    @Test func theLastPendingFixWithheldLeavesTheBreakOwedOnce() async {
        let state = MemoryEngineState(), zones = LiveZones(), sink = RecordingPointSink()
        sink.failures.withLock { $0 = .max }
        let first = engine(track, sink: sink, zones: zones, state: state)
        first.start(launch: .user)
        await settle("three pending") { pending(state).count == 3 }
        zones.set([Fix.zone(north: 123, radius: 20)])
        await settle("scrubbed") { pending(state).count == 2 }
        #expect(state.stored?.breakOwed == true)

        let saved = MemoryEngineState(state.stored)
        let nextSink = RecordingPointSink()
        let next = engine(
            [Fix.event(at: 60, north: 200), Fix.event(at: 70, north: 250)], sink: nextSink, zones: zones, state: saved)
        next.start(launch: .location)
        await settle("replayed and recorded") { nextSink.points.count == 4 }
        #expect(nextSink.points.map(\.breakBefore) == [false, false, true, false])
        #expect(saved.stored?.breakOwed == nil)
        first.stop()
        next.stop()
    }

    /// No event follows the zone change, so only the write itself can keep the break.
    @Test func aStayThatMayBeInsideIsNotSavedAndItsBreakIsOwedOnce() async {
        let fix = Fix.sample(at: 0, north: 0)
        let idle = IdleEngine(retryBase: .seconds(3600), stay: Stay(
            latitude: fix.latitude, longitude: fix.longitude, altitude: nil, horizontalAccuracy: 5,
            utcOffsetMinutes: 60, arrivedAt: Fix.time(0)))
        await settle("first write") { idle.state.writes >= 1 }
        let near = Fix.zone(north: 103, radius: 100)
        idle.zones.set([near])
        await settle("stay left out") { idle.state.stored?.stay == nil }
        #expect(idle.state.stored?.breakOwed == true)

        // The stay is still open in memory: with the zone gone it is saved again and nothing is owed.
        idle.zones.set([])
        await settle("stay back") { idle.state.stored?.stay != nil }
        #expect(idle.state.stored?.breakOwed == nil)

        idle.zones.set([near])
        await settle("left out again") { idle.state.stored?.stay == nil }
        let state = MemoryEngineState(idle.state.stored), sink = RecordingPointSink()
        let next = engine(
            [Fix.event(at: 60, north: -100), Fix.event(at: 70, north: -150)], sink: sink, zones: idle.zones,
            state: state)
        next.start(launch: .location)
        await settle("recorded") { sink.points.count == 2 }
        #expect(sink.points.map(\.breakBefore) == [true, false])
        #expect(state.stored?.breakOwed == nil)
        next.stop()
    }

    @Test func thePipelinesOwedBreakSurvivesARestartOnce() async {
        let state = MemoryEngineState(), zones = LiveZones()
        zones.set([Fix.zone(north: 200, radius: 50)])
        let sink = RecordingPointSink()
        // 30 m short of the zone with an accuracy of 40 m: withheld, and nothing follows it.
        let first = engine(
            [Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 120, accuracy: 40)], sink: sink, zones: zones,
            state: state)
        first.start(launch: .user)
        await settle("uncertain fix handled") { first.pipeline.owesBreak }
        first.stop()
        await first.finished()
        #expect(state.stored?.breakOwed == true)

        let nextSink = RecordingPointSink()
        let next = engine(
            [Fix.event(at: 60, north: 40), Fix.event(at: 70, north: 0)], sink: nextSink, zones: zones, state: state)
        next.start(launch: .user)
        await settle("recorded") { nextSink.points.count == 2 }
        #expect(nextSink.points.map(\.breakBefore) == [true, false])
        #expect(state.stored?.breakOwed == nil)
        next.stop()
    }

    /// The process ends straight after an uncertain fix: no stop, no stay and no commit follows it, so handling
    /// the fix is the only chance to save the break.
    @Test func anUncertainFixSavesItsBreakAtOnceAndOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "engine.json")
        let state = CountedFileState(url), zones = LiveZones(), sink = RecordingPointSink()
        zones.set([Fix.zone(north: 200, radius: 50)])
        let source = ScriptedLocationSource([Fix.event(at: 0, north: 0)], holdsOpen: true)
        let first = PhoneTrackingEngine(
            source: source, sink: sink, zones: zones, diagnostics: RecordingDiagnostics(), state: state,
            bootTime: { Fix.bootTime }, now: { Fix.start })
        var handled = 0
        first.onUsableFix = { handled += 1 }
        first.start(launch: .user)
        // The first point is stored and out of the journal before the next fix arrives.
        await settle("first point confirmed") {
            handled == 1 && sink.points.count == 1 && (try? state.load())?.pending == nil
        }
        #expect(try state.load()?.breakOwed == nil)
        let writes = state.writes

        source.push(Fix.event(at: 10, north: 120, accuracy: 40))
        await settle("uncertain fix handled") { handled == 2 }
        #expect(try state.load()?.breakOwed == true)
        #expect(state.writes == writes + 1)

        source.push(Fix.event(at: 20, north: 120, accuracy: 40))
        await settle("second uncertain fix handled") { handled == 3 }
        #expect(state.writes == writes + 1, "nothing changed, nothing written")

        let reopened = CountedFileState(url), nextSink = RecordingPointSink()
        #expect(try reopened.load()?.breakOwed == true)
        #expect(try reopened.load()?.stay == nil)
        #expect(try reopened.load()?.pending == nil)
        let next = PhoneTrackingEngine(
            source: ScriptedLocationSource([Fix.event(at: 60, north: 40), Fix.event(at: 70, north: 0)], holdsOpen: true),
            sink: nextSink, zones: zones, diagnostics: RecordingDiagnostics(), state: reopened,
            bootTime: { Fix.bootTime }, now: { Fix.start })
        next.start(launch: .location)
        await settle("recorded") { nextSink.points.count == 2 }
        #expect(nextSink.points.map(\.breakBefore) == [true, false])
        #expect(try reopened.load()?.breakOwed == nil)
        next.stop()
        first.stop()
        await next.finished()
        await first.finished()
    }

    /// The zone sleep's test for "outside" is the admission rule: a circle that only touches the rim is clear, and an
    /// unknown accuracy is not.
    @Test func outsideForASleepFollowsTheAdmissionRule() throws {
        let circles = [Fix.zone(north: 200, radius: 50)]
        let gap = try #require(ZoneSet(circles: circles).distanceToEdge(
            TrackingPipeline.point(from: Fix.sample(at: 0, north: 120))))
        let outside = { (accuracy: Double) in
            PhoneTrackingEngine.isConfidentlyOutside(Fix.sample(at: 0, north: 120, accuracy: accuracy), circles)
        }
        #expect(outside(gap))
        #expect(!outside(gap + 1))
        #expect(!outside(-1))
    }
}

/// The file store, counting its writes.
private final class CountedFileState: EngineStateStoring {
    private let file: FileEngineStateStore
    private let count = Mutex(0)
    var writes: Int { count.withLock { $0 } }

    init(_ url: URL) { file = FileEngineStateStore(url: url) }

    func load() throws -> EngineSnapshot? { try file.load() }

    func save(_ snapshot: EngineSnapshot) throws {
        try file.save(snapshot)
        count.withLock { $0 += 1 }
    }
}
