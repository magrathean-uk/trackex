import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// The ten-minute "Tracking is off" alert on the real engine: which of its states leave the alert waiting.
@MainActor
@Suite struct WatchdogWiringTests {
    private func start(_ segments: [[LocationEvent]], zones: [Zone] = []) -> ChainRig {
        let chain = ChainRig(
            ScriptedLocationSource(segments: segments, holdsOpen: true), zones: zones, clockStart: Fix.time(600))
        chain.engine.start(launch: .user)
        return chain
    }

    private func standing(_ chain: ChainRig) async -> Set<String> {
        // A quiet removes the alert outside the queue, so its task gets a turn first.
        await drainTasks()
        await chain.dog.notificationsSettled()
        return chain.centre.base.standing
    }

    private func silentAdds(_ chain: ChainRig) -> Int {
        chain.centre.base.scheduledIdentifiers.filter { $0 == WatchdogIdentifiers.silentAlert }.count
    }

    @Test func movementArmsItAndEveryUsableFixPushesIt() async {
        let chain = start([[Fix.event(at: 0, north: 0)]])
        await settle("fix handled") { chain.rig.sink.points.count == 1 }
        #expect(await standing(chain) == [WatchdogIdentifiers.silentAlert])
        #expect(silentAdds(chain) == 1)
        chain.clock.advance(60)
        // 5 m on: a usable fix the spacing does not store.
        chain.source.push(Fix.event(at: 60, north: 5))
        await settle("pushed") { silentAdds(chain) == 2 }
        #expect(chain.rig.sink.points.count == 1)
        chain.engine.stop()
    }

    @Test func aZoneSleepTakesItBackAndTheWakeArmsItAgain() async {
        let chain = start([[Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 250)], []], zones: [Zones.a])
        await settle("sleep") { chain.engine.isZoneSleeping && chain.source.isWaiting }
        #expect(await standing(chain).isEmpty)
        chain.source.exitZones()
        await settle("awake") { chain.source.updatesCount == 2 }
        #expect(await standing(chain) == [WatchdogIdentifiers.silentAlert])
        chain.engine.stop()
    }

    /// The stream gives up: nothing says that recording went quiet on purpose, so the alert stays, also after a restart
    /// that stays silent, and it shows ten minutes after the last fix, not after the restart.
    @Test func anOutageLeavesItWaiting() async {
        let chain = start([[Fix.event(at: 0, north: 0)], []])
        await settle("fix handled") { chain.rig.sink.points.count == 1 }
        chain.source.endStream()
        await settle("ended") { !chain.engine.isRunning }
        #expect(await standing(chain) == [WatchdogIdentifiers.silentAlert])
        chain.clock.advance(120)
        chain.engine.recover(.foreground)
        #expect(chain.engine.isRunning)
        #expect(await standing(chain) == [WatchdogIdentifiers.silentAlert])
        #expect(silentAdds(chain) == 1, "the restart does not schedule it anew")
        chain.clock.advance(PhoneWatchdog.silentSeconds - 121)
        #expect(chain.centre.delivered.isEmpty)
        chain.clock.advance(1)
        #expect(chain.centre.delivered.map(\.identifier) == [WatchdogIdentifiers.silentAlert])
        chain.engine.stop()
    }

    @Test func aStopTakesItBack() async {
        let chain = start([[Fix.event(at: 0, north: 0)]])
        await settle("fix handled") { chain.rig.sink.points.count == 1 }
        #expect(await standing(chain) == [WatchdogIdentifiers.silentAlert])
        chain.engine.stop()
        #expect(await standing(chain).isEmpty)
    }
}
