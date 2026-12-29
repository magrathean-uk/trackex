import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// A probed drain retains the fixes nobody heard. They are checked against the candidate it ends with before
/// that candidate can be restored (#187).
@MainActor
@Suite struct ProbeRecheckTests {
    struct Unheard: Sendable {
        var seconds: TimeInterval
        var accuracy: Double = 5
    }

    /// Fixes at 0 s, 10 s (in zone a) and 20 s (in zone b only); the commit of 10 s is held, so a probe starts
    /// on a drain towards a. Fixes nobody hears lie 220 m north: inside a, 30 m outside b.
    private func probedDrain() async -> ChainRig {
        let source = ScriptedLocationSource(segments: [
            [Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 220), Fix.event(at: 20, north: 440)], [], [], []
        ], holdsOpen: true)
        let chain = ChainRig(source, zones: [Zones.a, Zones.b], clockStart: Fix.time(300))
        chain.rig.sink.hold { $0.contains { $0.timestamp == Fix.time(10) } }
        chain.engine.start(launch: .user)
        await settle("zone-entry commit held") { chain.rig.sink.isHeld }
        chain.exit(north: nil)
        return chain
    }

    private func hear(_ fixes: [Unheard], in chain: ChainRig) {
        for fix in fixes {
            chain.engine.recover(unheard: UnheardLocationEvent(
                sample: Fix.sample(at: fix.seconds, north: 220, accuracy: fix.accuracy), epoch: chain.source.epoch))
        }
    }

    private func expire(_ chain: ChainRig) async {
        chain.clock.advance(61)
        await settle("expiry") { chain.watchdogEvents().contains("inconclusive") }
        await drainTasks()
    }

    @Test(arguments: [
        ([Unheard(seconds: 15)], true),                                             // older than b's candidate
        ([Unheard(seconds: 30)], false),
        ([Unheard(seconds: 30), Unheard(seconds: 40, accuracy: 500)], false),       // a later coarse fix hides nothing
        ([Unheard(seconds: 40, accuracy: 500)], true)
    ])
    func aProbeRestoresOnlyASleepNoRetainedFixContradicts(fixes: [Unheard], sleeps: Bool) async {
        let chain = await probedDrain()
        hear(fixes, in: chain)
        chain.rig.sink.release()
        await settle("probe replacement") { chain.source.updatesCount == 2 }
        await chain.timer(1)
        await expire(chain)
        #expect(chain.engine.isZoneSleeping == sleeps)
        #expect(chain.rig.waits == (sleeps ? 1 : 0))
        #expect(chain.rig.zoneTransitions().contains("restore") == sleeps)
        #expect(chain.rig.zoneTransitions().contains("unheard_exit") != sleeps)
        chain.engine.stop()
    }

    /// Zone b is widened during the drain to hold the fix at 30 s: the check uses the circles the drain ends with.
    @Test func aZoneWidenedDuringTheDrainIsTheOneRetainedFixesAreCheckedAgainst() async {
        let chain = await probedDrain()
        hear([Unheard(seconds: 30)], in: chain)
        chain.rig.zones.publish([Zones.a, Zones.resized(Zones.b, radius: 140)])
        await settle("edit applied") { chain.rig.snapshots == 2 }
        chain.rig.sink.release()
        await settle("probe replacement") { chain.source.updatesCount == 2 }
        await chain.timer(1)
        await expire(chain)
        #expect(chain.engine.isZoneSleeping)
        #expect(!chain.rig.zoneTransitions().contains("unheard_exit"))
        chain.engine.stop()
    }

    @Test func anEditOfTheCandidateAfterTheDrainStillEndsTheProbe() async {
        let chain = await probedDrain()
        hear([Unheard(seconds: 15)], in: chain)
        chain.rig.sink.release()
        await settle("probe replacement") { chain.source.updatesCount == 2 }
        await chain.timer(1)
        chain.rig.zones.publish([Zones.a, Zones.resized(Zones.b, radius: 140)])
        await settle("edit applied") { chain.rig.snapshots == 2 }
        chain.clock.advance(61)
        await settle("expiry") {
            chain.watchdogEvents().contains("alert") || chain.watchdogEvents().contains("inconclusive")
        }
        await drainTasks()
        #expect(!chain.engine.isZoneSleeping)
        #expect(!chain.rig.zoneTransitions().contains("restore"))
        chain.engine.stop()
    }
}
