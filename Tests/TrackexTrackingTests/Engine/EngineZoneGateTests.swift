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
}
