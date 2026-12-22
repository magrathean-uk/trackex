import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexTracking

/// After the live stream gave up (the source ends its stream), the engine reports not running and both
/// restart paths revive it without a second registration of the monitors or a second live stream.
@MainActor
@Suite struct EngineOutageTests {
    private func outage() async -> EngineRig {
        let rig = EngineRig(ScriptedLocationSource(
            segments: [[Fix.event(at: 0, north: 0)], [Fix.event(at: 100, north: 500)]], endsEachStream: true))
        _ = await rig.run()
        return rig
    }

    @Test func aForegroundActivationRevivesTheEngineOnTheSessionsItKept() async {
        let rig = await outage()
        #expect(!rig.engine.isRunning)
        // The shell's check when the app comes to the front.
        if !rig.engine.isRunning { rig.engine.start(launch: .user) }
        #expect(rig.engine.isRunning)
        await rig.engine.finished()
        #expect(rig.source.calls == [
            .authorization, .beginSessions, .updates, .authorization, .updates
        ], "one new live stream, no second registration of the monitors")
        #expect(rig.sink.points.map(\.timestamp) == [0, 100].map(Fix.time))
    }

    @Test func aRunningEngineIsNotStartedASecondTime() async {
        let rig = EngineRig(ScriptedLocationSource([], holdsOpen: true))
        rig.engine.start(launch: .user)
        if !rig.engine.isRunning { rig.engine.start(launch: .user) }
        rig.engine.start(launch: .location)
        #expect(rig.source.calls.filter { $0 == .updates }.count == 1)
        #expect(rig.source.calls.filter { $0 == .beginSessions }.count == 1)
        rig.engine.stop()
    }

    @Test func theWatchdogsRegionExitRestartRevivesTheEngine() async {
        let rig = await outage()
        let engine = rig.engine
        let centre = FakeWatchdogCentre(), clock = VirtualClock(WatchdogFixtures.point(metresNorth: 0, at: 300).timestamp)
        let dog = PhoneWatchdog(
            centre: centre, recentPoint: { nil }, engineState: { engine.watchdogState },
            restart: { engine.restart($0) }, clock: { clock.now }, wait: { try await clock.wait($0) })
        let exit = WatchdogRegionExit(
            circle: ZoneCircle(centre: WatchdogFixtures.origin, radiusMetres: 200),
            fix: WatchdogFix(coordinate: WatchdogFixtures.point(metresNorth: 500).coordinate, horizontalAccuracy: 10,
                             timestamp: clock.now))
        dog.regionDidExit(exit)
        #expect(engine.isRunning, "the exit started the idle engine in the same turn")
        await settle("timer") { clock.installed == 1 }
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 550, at: 301))
        await engine.finished()
        #expect(rig.source.calls.filter { $0 == .beginSessions }.count == 1, "the monitors were not registered again")
        #expect(rig.source.calls.filter { $0 == .updates }.count == 2)
        #expect(rig.diagnostics.events(.launch).last?.fields["reason"] == .string("location"))
    }

    /// Issue #40: an unheard moving fix that restarts an idle engine is stored once, through the new run,
    /// although the replacement stream stays silent.
    @Test func anIdleRecoveryStoresTheUnheardFixThatWokeIt() async {
        let rig = EngineRig(ScriptedLocationSource(
            segments: [[Fix.event(at: 0, north: 0)], []], endsEachStream: true))
        _ = await rig.run()
        #expect(!rig.engine.isRunning)
        rig.engine.recover(unheard: UnheardLocationEvent(
            sample: Fix.sample(at: 100, north: 500), epoch: rig.source.epoch))
        #expect(rig.engine.isRunning)
        await rig.engine.finished()
        #expect(rig.source.updatesCount == 2)
        #expect(rig.sink.points.map(\.timestamp) == [0, 100].map(Fix.time))
    }

    /// #97: a visit arrival that wakes an idle engine (monitoring still on after the stream gave up) opens
    /// the stay and saves its arrival marker, as it would during a stream.
    @Test func anIdleRecoveryByAVisitArrivalOpensTheStayWithItsMarker() async {
        let rig = EngineRig(ScriptedLocationSource(
            segments: [[Fix.event(at: 0, north: 0)], []], endsEachStream: true))
        _ = await rig.run()
        #expect(!rig.engine.isRunning)
        rig.engine.recover(unheard: UnheardLocationEvent(
            event: .visit(.arrived, Fix.sample(at: 100, north: 500)), epoch: rig.source.epoch))
        #expect(rig.engine.isRunning)
        await rig.engine.finished()
        #expect(rig.sink.points.map(\.event) == [nil, .arrived])
        #expect(rig.sink.points.map(\.timestamp) == [0, 100].map(Fix.time))
        #expect(rig.engine.stay?.arrivedAt == Fix.time(100))
    }

    @Test func anIdleRecoveryByACoarseVisitBesideAZoneStoresNothing() async {
        let rig = EngineRig(ScriptedLocationSource(
            segments: [[Fix.event(at: 0, north: 0)], []], endsEachStream: true), zones: [Fix.zone(north: 700, radius: 100)])
        _ = await rig.run()
        rig.engine.recover(unheard: UnheardLocationEvent(
            event: .visit(.arrived, Fix.sample(at: 100, north: 500, accuracy: 150)), epoch: rig.source.epoch))
        #expect(rig.engine.isRunning)
        await rig.engine.finished()
        #expect(rig.sink.points.map(\.timestamp) == [Fix.time(0)])
        #expect(rig.engine.stay == nil)
    }

    /// Issue #40: a run superseded before it consumed its recovery fix does not commit it.
    @Test func aSupersededRecoveryRunDoesNotCommitItsFix() async {
        let rig = EngineRig(ScriptedLocationSource(
            segments: [[Fix.event(at: 0, north: 0)], [], []], endsEachStream: true))
        _ = await rig.run()
        rig.engine.recover(unheard: UnheardLocationEvent(
            sample: Fix.sample(at: 100, north: 500), epoch: rig.source.epoch))
        rig.engine.stop()
        rig.engine.start(launch: .user)
        await rig.engine.finished()
        #expect(rig.source.updatesCount == 3)
        #expect(rig.sink.points.map(\.timestamp) == [Fix.time(0)])
    }

    @Test func aStopAfterTheOutageEndsTheKeptSessionsAndALaterStartRegistersNewOnes() async {
        let rig = await outage()
        rig.engine.stop()
        #expect(rig.source.calls.last == .invalidate)
        rig.engine.start(launch: .user)
        await rig.engine.finished()
        #expect(rig.source.calls.filter { $0 == .beginSessions }.count == 2)
    }
}
