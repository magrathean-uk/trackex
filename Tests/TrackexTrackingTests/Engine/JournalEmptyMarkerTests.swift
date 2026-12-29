import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// Issues 164 and 190: without a current zone list, an end of stream without points is still saved, as it holds no
/// position. A stay or a point still holds the write back.
@MainActor
@Suite struct JournalEmptyMarkerTests {
    /// Lies between the old route (0 m) and the next movement (2000 m).
    let home = Zone(id: UUID(), name: "home", circle: Fix.zone(north: 1000, radius: 100))

    enum Unknown: CaseIterable { case ended, replaced, beforeFirstList }

    /// The process ends after a stop whose end of stream the sink never took. The next one replays it, so no edge
    /// joins the old route to the next movement: without it the sink draws rim points across the zone between them.
    @Test(arguments: Unknown.allCases)
    func aStopWithoutAZoneListKeepsItsEndOfStreamAcrossARelaunch(unknown: Unknown) async throws {
        let sink = RecordingPointSink(zones: [home.circle])
        let zones = ScriptedZoneObserver([home])
        zones.holdInitial(unknown == .beforeFirstList)
        let source = ScriptedLocationSource([], holdsOpen: true)
        let state = MemoryEngineState()
        let engine = makeEngine(source, sink, zones, state)
        engine.zoneObservationPause = .seconds(3600)
        engine.start(launch: .user)
        if unknown == .beforeFirstList {
            let old = TrackingPipeline.point(from: Fix.sample(at: 0, north: 0))
            _ = try await sink.commit([old], origin: .phone, endOfStream: false)
        } else {
            source.push(Fix.event(at: 0, north: 0))
            await settle("the old route is stored") {
                sink.points.count == 1 && engine.journal.isEmpty && engine.snapshot != nil
            }
        }
        await loseList(unknown, engine, zones)
        #expect(engine.journalZones == nil)
        #expect(engine.stay == nil)

        sink.failures.withLock { $0 = .max }
        engine.stop()
        let saved = state.stored
        #expect(saved?.pending?.map(\.endOfStream) == [true], "the end of stream is durable")
        #expect(saved?.pending?.flatMap(\.points).isEmpty == true)
        #expect(saved?.stay == nil)
        #expect(!engine.journalWrites.dirty)
        await engine.commits?.value
        #expect(state.stored == saved, "a failed delivery keeps it")

        sink.failures.withLock { $0 = 0 }
        let nextSource = ScriptedLocationSource([], holdsOpen: true)
        let nextState = MemoryEngineState(saved)
        let next = makeEngine(nextSource, sink, ScriptedZoneObserver([home]), nextState)
        next.start(launch: .location)
        nextSource.push(Fix.event(at: 100, north: 2000))
        await settle("the next movement") { sink.points.count == 2 }
        next.stop()
        await next.finished()
        #expect(sink.commits.map(\.points.count) == [1, 0, 1, 0], "replayed once, before the next movement")
        #expect(sink.stored.map(\.timestamp) == [0, 100].map(Fix.time))
        #expect(sink.stored.allSatisfy { !$0.synthetic }, "nothing joins the old route to the next movement")
        #expect(nextState.stored?.pending == nil)
        zones.endAll()
    }

    private func loseList(_ unknown: Unknown, _ engine: PhoneTrackingEngine, _ zones: ScriptedZoneObserver) async {
        switch unknown {
        case .ended:
            zones.endAll()
            await settle("the observation ended") { engine.snapshot == [] }
        case .replaced:
            zones.holdInitial(true)
            engine.openZoneObservation()
        case .beforeFirstList:
            break
        }
    }

    /// An open stay is a position: the stop's end of stream waits for a zone list, and the saved state stays as it was.
    @Test func anOpenStayHoldsTheStopsWrite() async {
        let sink = RecordingPointSink(), zones = ScriptedZoneObserver([])
        let source = ScriptedLocationSource([], holdsOpen: true)
        let state = MemoryEngineState()
        let engine = makeEngine(source, sink, zones, state)
        engine.zoneObservationPause = .seconds(3600)
        engine.start(launch: .user)
        source.push(Fix.event(at: 0, north: 0), .stationary(true))
        await settle("the stay is stored") {
            engine.stay != nil && engine.journal.isEmpty && state.stored?.stay != nil && state.stored?.pending == nil
        }
        zones.endAll()
        // Not `snapshot == []`: with no zones it is already empty while the list is still current.
        await settle("the observation ended") { engine.journalZones == nil }
        let before = state.stored

        sink.failures.withLock { $0 = .max }
        engine.stop()
        await engine.commits?.value
        #expect(state.stored == before)
        #expect(engine.journalWrites.dirty)
        zones.endAll()
    }

    /// An unconfirmed point beside the end of stream holds the whole write: saving the marker alone would erase it.
    @Test func aMixedJournalHoldsTheStopsWrite() async {
        let sink = RecordingPointSink(), zones = ScriptedZoneObserver([])
        sink.failures.withLock { $0 = .max }
        let source = ScriptedLocationSource([], holdsOpen: true)
        let state = MemoryEngineState()
        let engine = makeEngine(source, sink, zones, state)
        engine.zoneObservationPause = .seconds(3600)
        engine.start(launch: .user)
        source.push(Fix.event(at: 0, north: 0))
        await settle("the point is saved") {
            state.stored?.pending?.flatMap(\.points).count == 1 && engine.snapshot != nil
        }
        zones.endAll()
        // Not `snapshot == []`: with no zones it is already empty while the list is still current.
        await settle("the observation ended") { engine.journalZones == nil }
        let before = state.stored

        engine.stop()
        await engine.commits?.value
        #expect(state.stored == before)
        #expect(engine.journal.map(\.endOfStream) == [false, true])
        #expect(engine.journalWrites.dirty)
        zones.endAll()
    }

    /// A state not read yet may hold anything: no end of stream replaces it.
    @Test func aStopBeforeTheStateIsReadWritesNothing() async {
        let zones = ScriptedZoneObserver([])
        zones.holdInitial(true)
        let state = MemoryEngineState(locked: true)
        let engine = makeEngine(ScriptedLocationSource([], holdsOpen: true), RecordingPointSink(), zones, state)
        engine.start(launch: .user)
        engine.stop()
        await engine.commits?.value
        #expect(state.writesWhileLocked == 0)
        #expect(state.stored == nil)
        zones.endAll()
    }

    private func makeEngine(
        _ source: ScriptedLocationSource, _ sink: RecordingPointSink, _ zones: ScriptedZoneObserver,
        _ state: MemoryEngineState
    ) -> PhoneTrackingEngine {
        PhoneTrackingEngine(
            source: source, sink: sink, zones: zones, diagnostics: RecordingDiagnostics(), state: state,
            bootTime: { Fix.bootTime }, now: { Fix.start })
    }
}
