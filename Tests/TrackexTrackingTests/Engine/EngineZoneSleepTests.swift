import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// Zone sleep: entering a zone stops location updates until the zone exit event.
@MainActor
@Suite struct EngineZoneSleepTests {
    /// Covers 200 m to 400 m north of the origin.
    let zone = Fix.zone(north: 300, radius: 100)
    let farZone = Fix.zone(north: 5000, radius: 100)

    @Test func enteringAZoneStopsUpdatesAndWaitsForTheExitThenResumes() async {
        let source = ScriptedLocationSource(segments: [
            [
                Fix.event(at: 0, north: 0),
                Fix.event(at: 10, north: 50),
                Fix.event(at: 20, north: 100),
                Fix.event(at: 30, north: 150),
                Fix.event(at: 40, north: 210),              // inside: the stream is sealed
                Fix.event(at: 50, north: 300)               // still buffered: drained, and still inside
            ],
            [Fix.event(at: 100, north: 450), Fix.event(at: 110, north: 500)]
        ])
        let rig = EngineRig(source, zones: [zone, farZone])
        rig.engine.start(launch: .user)
        await rig.settle { source.isWaiting }

        #expect(source.calls == [.authorization, .beginSessions, .updates, .updatesCancelled, .waitUntilOutside([zone])],
                "updates stop before the wait, which names only the zone that holds the fix")
        #expect(rig.engine.isZoneSleeping)
        #expect(rig.sink.points.map(\.timestamp) == [0, 10, 20, 30, 40, 50].map(Fix.time),
                "the inside fixes go to the sink, which drops them and places the rim point; the tail is drained")
        #expect(rig.sink.commits.allSatisfy { !$0.endOfStream }, "a zone entry continues the stream")
        #expect(rig.diagnostics.events(.zone).map(\.fields) == [["transition": .string("enter"), "zones": .int(1)]])

        for _ in 0..<50 { await Task.yield() }
        #expect(source.calls.count == 5, "no new updates while asleep")

        source.exitZones()
        await rig.engine.finished()
        // A stream that ends on its own keeps the sessions and the relaunch monitors; only a stop ends them.
        #expect(source.calls.last == .updates)
        #expect(!source.calls.contains(.invalidate))
        #expect(!rig.engine.isZoneSleeping)
        #expect(rig.sink.points.map(\.timestamp) == [0, 10, 20, 30, 40, 50, 100, 110].map(Fix.time))
        #expect(rig.diagnostics.events(.zone).map { $0.fields["transition"] } == [.string("enter"), .string("exit")])
        #expect(rig.diagnostics.events(.wake).map(\.fields).contains(["trigger": .string("zone_exit")]))
    }

    @Test func aNewerOutsideFixInTheBufferedTailCancelsTheSleep() async {
        let source = ScriptedLocationSource(segments: [
            [Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 150), Fix.event(at: 20, north: 250),
             Fix.event(at: 30, north: 450)],
            [Fix.event(at: 40, north: 500)]
        ])
        let rig = EngineRig(source, zones: [zone])
        _ = await rig.run()
        #expect(!source.calls.contains { if case .waitUntilOutside = $0 { true } else { false } })
        #expect(source.calls.filter { $0 == .updates }.count == 2, "the sealed stream is replaced at once")
        #expect(rig.sink.points.map(\.timestamp) == [0, 10, 20, 30, 40].map(Fix.time))
        #expect(rig.diagnostics.events(.zone).isEmpty)
    }

    @Test func stopDuringAZoneSleepCancelsTheWait() async {
        let source = ScriptedLocationSource(segments: [[Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 250)], []])
        let rig = EngineRig(source, zones: [zone])
        rig.engine.start(launch: .user)
        await rig.settle { source.isWaiting }
        #expect(rig.engine.isZoneSleeping && source.isWaiting, "asleep, so the stop has a wait to cancel")
        rig.engine.stop()
        await rig.engine.finished()
        #expect(!source.isWaiting)
        #expect(source.calls.last == .invalidate)
        #expect(!source.calls.dropLast().contains(.invalidate))
        #expect(source.calls.filter { $0 == .updates }.count == 1, "a stopped engine does not resume")
        #expect(rig.sink.commits.allSatisfy { !$0.endOfStream },
                "nothing is held inside a zone, and ending the stream would lose the re-entry break")
        #expect(!rig.engine.isZoneSleeping)
        #expect(rig.diagnostics.states().last == "stopped")
    }

    /// The engine's commits through the real `ZoneFilter`: the track leaves the outside at the rim, has no
    /// point inside, and starts again after the wake at a re-entry rim point with `breakBefore`.
    @Test func aZoneSleepKeepsTheFilterStateSoTheTrackBreaksAtTheZone() async {
        let source = ScriptedLocationSource(segments: [
            [Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 100), Fix.event(at: 20, north: 150),
             Fix.event(at: 30, north: 250)],                 // inside: sleep
            [Fix.event(at: 100, north: 450), Fix.event(at: 110, north: 500)]
        ], exitsAtOnce: true)
        let rig = EngineRig(source, zones: [zone])
        _ = await rig.run()
        let stored = rig.sink.stored
        #expect(!stored.contains { ZoneSet(circles: [zone]).contains($0) }, "no stored point lies inside the zone")
        #expect(stored.filter { !$0.synthetic }.map(\.timestamp) == [0, 10, 20, 100, 110].map(Fix.time))
        #expect(stored.map(\.synthetic) == [false, false, false, true, true, false, false])
        let exit = stored[3]
        let reentry = stored[4]
        #expect(!exit.breakBefore && exit.timestamp > Fix.time(20) && exit.timestamp < Fix.time(30),
                "the rim point where the track enters the zone, before the sleep")
        #expect(reentry.breakBefore, "the first fix after the wake starts a new segment at the rim")
        #expect(reentry.timestamp > Fix.time(30) && reentry.timestamp < Fix.time(100))
        #expect(stored.filter(\.breakBefore).count == 1)
        #expect(rig.sink.commits.map(\.endOfStream).filter { $0 } == [true], "only the end of the stream ends it")
    }

    @Test func aStopDuringAZoneSleepKeepsTheReentryBreakForTheNextRecording() async {
        let source = ScriptedLocationSource(segments: [
            [Fix.event(at: 0, north: 100), Fix.event(at: 10, north: 250)],
            [Fix.event(at: 60, north: 450), Fix.event(at: 70, north: 500)]
        ])
        let rig = EngineRig(source, zones: [zone])
        rig.engine.start(launch: .user)
        await rig.settle { source.isWaiting }
        rig.engine.stop()
        await rig.engine.finished()
        rig.engine.start(launch: .user)
        await rig.engine.finished()
        let stored = rig.sink.stored
        #expect(!stored.contains { ZoneSet(circles: [zone]).contains($0) })
        #expect(stored.map(\.synthetic) == [false, true, true, false, false])
        #expect(stored.map(\.breakBefore) == [false, false, true, false, false])
    }

    @Test func aStayNextToAZoneClosesBeforeTheEntryFix() async {
        let source = ScriptedLocationSource(segments: [[
            Fix.event(at: 0, north: 150),
            .stationary(true),
            .stationary(false),
            Fix.event(at: 600, north: 205)                  // 55 m on, 5 m inside the zone
        ], []], exitsAtOnce: true)
        let rig = EngineRig(source, zones: [zone])
        _ = await rig.run()
        #expect(rig.sink.points.map(\.event) == [nil, .arrived, .left, nil])
        #expect(rig.sink.points.last?.timestamp == Fix.time(600))
        #expect(rig.engine.stay == nil)
    }

    @Test func aPoorFixInsideAZoneDoesNotSleep() async {
        let source = ScriptedLocationSource([Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 300, accuracy: 80)])
        let rig = EngineRig(source, zones: [zone])
        _ = await rig.run()
        #expect(!source.calls.contains { if case .waitUntilOutside = $0 { true } else { false } })
    }

    @Test func overlappingZonesAreLeftTogether() async {
        let other = Fix.zone(north: 350, radius: 100)
        let source = ScriptedLocationSource(segments: [[Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 300)], []],
                                            exitsAtOnce: true)
        let rig = EngineRig(source, zones: [zone, other, farZone])
        _ = await rig.run()
        #expect(source.calls.contains(.waitUntilOutside([zone, other])))
        #expect(source.calls.filter { $0 == .updates }.count == 2)
    }

    @Test func aStationaryDeviceInsideAZoneStillSleeps() async {
        let source = ScriptedLocationSource(segments: [[.stationary(true), Fix.event(at: 0, north: 300)], []],
                                            exitsAtOnce: true)
        let rig = EngineRig(source, zones: [zone])
        _ = await rig.run()
        #expect(source.calls.contains(.waitUntilOutside([zone])))
        #expect(rig.sink.points.allSatisfy { $0.event == nil }, "no arrived marker for a stay inside a zone")
    }
}
