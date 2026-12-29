import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// #29 follow-up (F-230): a break recovered late stays owed through events that make no point.
@MainActor
@Suite struct RecoveryOwedBreakTests {
    enum Early: CaseIterable {
        case stationary, blocked, unusable

        var event: LocationEvent {
            switch self {
            case .stationary: .stationary(true)
            case .blocked: .blocked(.unavailable)
            case .unusable: Fix.event(at: 0, north: 0, accuracy: 200)
            }
        }
    }

    /// `atEnqueue`: the store becomes readable unnoticed, so the first point's own commit reads it. Otherwise a zone
    /// list reads it before any point exists.
    @Test(arguments: Early.allCases, [true, false])
    func aBreakRecoveredAfterAnEventGoesOnTheFirstPoint(early: Early, atEnqueue: Bool) async {
        let state = MemoryEngineState(EngineSnapshot(bootTime: Fix.bootTime, breakOwed: true), locked: true)
        let source = ScriptedLocationSource([], holdsOpen: true)
        let zones = LiveZones(), sink = RecordingPointSink()
        let engine = PhoneTrackingEngine(
            source: source, sink: sink, zones: zones, diagnostics: RecordingDiagnostics(), state: state,
            bootTime: { Fix.bootTime }, now: { Fix.start })
        engine.start(launch: .location)
        await settle("zones read") { engine.snapshot != nil }
        source.push(early.event)
        await settle("early event handled") { !engine.pipelineUntouched }
        #expect(!engine.stateRecovered && sink.points.isEmpty)

        state.unlock()
        if !atEnqueue {
            zones.set([])
            await settle("recovered") { engine.stateRecovered }
            #expect(state.stored?.breakOwed == true, "still owed while no point has it")
        }
        source.push(.stationary(false), Fix.event(at: 10, north: 100), Fix.event(at: 20, north: 140))
        await settle("recorded") { sink.points.count == 2 }
        #expect(sink.points.map(\.breakBefore) == [true, false])
        #expect(state.stored?.breakOwed == nil)
        engine.stop()
        await engine.finished()
    }
}
