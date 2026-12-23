import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// A stream that ended on its own leaves a stretch nobody recorded: the next point starts a new segment, so no route
/// is drawn across a zone passed in between.
@MainActor
@Suite struct EngineOutageBreakTests {
    @Test func theFirstPointAfterAnOutageBreaksTheRouteAcrossAZone() async {
        let source = ScriptedLocationSource(segments: [
            [Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 250)],
            [],
            [Fix.event(at: 60, north: 450), Fix.event(at: 70, north: 500)]
        ])
        let zone = Fix.zone(north: 300, radius: 100)
        let rig = EngineRig(source, zones: [zone])
        rig.engine.start(launch: .user)
        await rig.settle { source.isWaiting }
        source.exitZones()
        await rig.settle { source.updatesCount == 2 }
        // Awake inside the zone, and the stream gives up before its first fix.
        source.endStream()
        await rig.settle { !rig.engine.isRunning }
        rig.engine.start(launch: .user)
        await rig.engine.finished()
        let stored = rig.sink.stored
        #expect(!stored.contains { ZoneSet(circles: [zone]).contains($0) })
        #expect(stored.filter { $0.timestamp >= Fix.time(60) }.map(\.breakBefore) == [true, false])
    }

    /// The process ends between the outage and the next recording: the break is owed across it, once.
    @Test func theBreakIsStillOwedAfterAProcessExit() async {
        let state = MemoryEngineState()
        _ = await EngineRig(ScriptedLocationSource([Fix.event(at: 0, north: 0)]), state: state).run()
        #expect(state.stored?.breakOwed == true)

        let next = EngineRig(ScriptedLocationSource([Fix.event(at: 60, north: 450), Fix.event(at: 70, north: 500)],
                                                    holdsOpen: true), state: state)
        next.engine.start(launch: .location)
        await next.settle { next.sink.points.count == 2 }
        #expect(next.sink.points.map(\.breakBefore) == [true, false])
        #expect(state.stored?.breakOwed == nil, "given to the point, not kept for the next recording")
        next.engine.stop()
        await next.engine.finished()
    }
}
