import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexTracking

/// A fresh install records nothing until its zones are settled (DEC-062): `start` is held, every caller retries.
@MainActor
@Suite struct EngineZoneGateTests {
    @Test func startIsHeldUntilTheZonesAreSettled() {
        let settled = Mutex(false)
        let source = ScriptedLocationSource([], holdsOpen: true)
        let rig = EngineRig(source, zonesSettled: { settled.withLock { $0 } })
        rig.engine.start(launch: .user)
        #expect(!rig.engine.isRunning)
        #expect(!source.calls.contains(.beginSessions) && !source.calls.contains(.updates))
        #expect(rig.diagnostics.events(.session).contains { $0.fields["state"] == .string("held_for_zones") })
        // A pause-region exit or a relaunch event goes through the same gate.
        rig.engine.pauseRegionDidExit()
        #expect(!rig.engine.isRunning)
        settled.withLock { $0 = true }
        rig.engine.start(launch: .user)
        #expect(rig.engine.isRunning)
        #expect(source.calls.contains(.beginSessions))
        rig.engine.stop()
    }

    /// A restart held by the gate opened nothing and says so: the watchdog waits for no fix and schedules no
    /// alert. Once the zones settle, one start opens one stream, which a later exit then recovers as usual.
    @Test func aRestartHeldForZonesIsNotReportedAsStarted() async {
        let settled = Mutex(false)
        let source = ScriptedLocationSource([], holdsOpen: true)
        let rig = EngineRig(source, zonesSettled: { settled.withLock { $0 } })
        let engine = rig.engine
        let centre = FakeWatchdogCentre(), log = RecordingLog()
        let clock = VirtualClock(WatchdogFixtures.point(metresNorth: 0, at: 300).timestamp)
        let dog = PhoneWatchdog(
            centre: centre, engineState: { engine.watchdogState }, restart: { engine.restart($0) }, log: log,
            clock: { clock.now }, wait: { try await clock.wait($0) })
        let exit = WatchdogRegionExit(
            circle: ZoneCircle(centre: WatchdogFixtures.origin, radiusMetres: 200),
            fix: WatchdogFix(
                coordinate: WatchdogFixtures.point(metresNorth: 500).coordinate, horizontalAccuracy: 10,
                timestamp: clock.now))
        let opened = { (call: ScriptedLocationSource.Call) in source.calls.filter { $0 == call }.count }

        for cause in [EngineRestartCause.watchdog, .watchdogProbe, .tap] {
            #expect(engine.restart(cause) == .blocked)
        }
        dog.regionDidExit(exit)
        await dog.notificationsSettled()
        #expect(!engine.isRunning)
        #expect(opened(.beginSessions) == 0 && opened(.updates) == 0)
        #expect(log.names == ["restart"])
        #expect(dog.recovery == nil && dog.timerTask == nil, "no deadline for a stream that never opened")
        #expect(centre.scheduledIdentifiers.isEmpty)

        settled.withLock { $0 = true }
        engine.start(launch: .user)
        #expect(engine.isRunning)
        #expect(opened(.beginSessions) == 1 && opened(.updates) == 1)
        dog.regionDidExit(exit)
        #expect(dog.recovery?.confirmed == true)
        dog.endRecovery()
        engine.stop()
    }

    /// The gate and an explicit stop are separate: settled zones do not lift the stop, only a tap does.
    @Test func anExplicitStopStaysBlockedWhenTheZonesSettle() {
        let settled = Mutex(true)
        let rig = EngineRig(ScriptedLocationSource([], holdsOpen: true), zonesSettled: { settled.withLock { $0 } })
        rig.engine.start(launch: .user)
        rig.engine.stop()
        settled.withLock { $0 = false }
        #expect(rig.engine.restart(.watchdog) == .blocked)
        settled.withLock { $0 = true }
        #expect(rig.engine.restart(.watchdog) == .blocked)
        #expect(!rig.engine.isRunning)
        #expect(rig.engine.restart(.tap) == .started)
        #expect(rig.engine.isRunning)
        rig.engine.stop()
    }
}
