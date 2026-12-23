import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// The leave circle follows the phone at every exit. The region monitor reports only a crossing of the circle set
/// last, so a circle left behind would make each later exit impossible.
@MainActor
@Suite struct WatchdogCircleTests {
    @MainActor
    private final class Engine {
        var state: WatchdogEngineState
        var causes: [EngineRestartCause] = []
        init(_ state: WatchdogEngineState) { self.state = state }
        func restart(_ cause: EngineRestartCause) -> EngineRestartOutcome {
            causes.append(cause)
            return .reopening
        }
    }

    private struct Rig {
        let dog: PhoneWatchdog
        let monitor: FakeWatchdogRegionMonitor
        let engine: Engine
        let clock: VirtualClock
        let episode = InMemoryWatchdogEpisodeStore()

        /// The phone moves up the track; Core Location knows its place unless `fix` is false.
        @MainActor
        func move(_ metresNorth: Double, fix: Bool = true) {
            let place = WatchdogFixtures.point(metresNorth: metresNorth).coordinate
            monitor.move(to: place, fix: fix ? WatchdogFix(
                coordinate: place, horizontalAccuracy: 10, timestamp: clock.now) : nil)
        }

        @MainActor
        init(_ state: WatchdogEngineState) {
            let clock = VirtualClock(WatchdogFixtures.point(metresNorth: 0, at: 300).timestamp)
            let monitor = FakeWatchdogRegionMonitor(phone: WatchdogFixtures.origin), engine = Engine(state)
            let dog = PhoneWatchdog(
                centre: FakeWatchdogCentre(clock: clock), episode: episode, regionMonitor: monitor,
                recentPoint: { WatchdogFixtures.point(metresNorth: 0).timestamp }, engineState: { engine.state },
                restart: { engine.restart($0) }, clock: { clock.now }, wait: { try await clock.wait($0) })
            monitor.start { [weak dog] in dog?.regionDidExit($0) }
            monitor.monitor(ZoneCircle(centre: WatchdogFixtures.origin, radiusMetres: WatchdogDefaults.leaveRadiusMetres))
            self.dog = dog
            self.monitor = monitor
            self.engine = engine
            self.clock = clock
        }
    }

    /// The restart brings no point: the circle moves with the phone, so every further 300 m is another attempt.
    @Test func aRestartWithoutAPointIsRetriedAsThePhoneTravelsOn() async {
        let rig = Rig(WatchdogEngineState(phase: .awake))
        rig.move(500)
        #expect(rig.engine.causes.count == 1)
        #expect(rig.monitor.circles.last?.centre == WatchdogFixtures.point(metresNorth: 500).coordinate)
        await settle("timer") { rig.clock.installed == 1 }
        rig.clock.advance(61)
        await settle("episode opened") { rig.episode.isStoppedEpisodeOpen() }
        rig.move(1000)
        rig.move(1500)
        #expect(rig.engine.causes.count == 3, "one retry for each circle left")
        await rig.dog.notificationsSettled()
    }

    /// An exit without a usable place asks for one fix; the circle follows when it comes.
    @Test func anExitWithoutAFixMovesTheCircleOnceOneArrives() async {
        let rig = Rig(WatchdogEngineState(phase: .awake))
        rig.move(500, fix: false)
        #expect(rig.monitor.circles.count == 1, "nothing says where the phone is")
        #expect(rig.monitor.isFixRequested)
        rig.move(1000, fix: false)
        #expect(rig.engine.causes.count == 1, "outside a circle it has already left, no exit comes")
        let place = WatchdogFixtures.point(metresNorth: 1000).coordinate
        rig.monitor.give(WatchdogFix(coordinate: place, horizontalAccuracy: 60, timestamp: rig.clock.now))
        #expect(rig.monitor.circles.last?.centre == place)
        await settle("timer") { rig.clock.installed == 1 }
        rig.clock.advance(61)
        await settle("episode opened") { rig.episode.isStoppedEpisodeOpen() }
        rig.move(1500)
        #expect(rig.engine.causes.count == 2)
        await rig.dog.notificationsSettled()
    }

    /// The fix comes after a newer stored point, or is itself old: the circle stays where the point put it.
    @Test func aRequestedFixOlderThanTheLastPointOrStaleIsIgnored() async {
        let rig = Rig(WatchdogEngineState(phase: .awake))
        rig.move(500, fix: false)
        let requestedAt = rig.clock.now
        rig.clock.advance(5)
        rig.dog.recordedPhoneFix(WatchdogFixtures.point(metresNorth: 700, at: 305))
        let circles = rig.monitor.circles
        #expect(circles.last?.centre == WatchdogFixtures.point(metresNorth: 700).coordinate)
        rig.monitor.give(WatchdogFix(
            coordinate: WatchdogFixtures.point(metresNorth: 500).coordinate, horizontalAccuracy: 10, timestamp: requestedAt))
        #expect(rig.monitor.circles == circles)

        rig.clock.advance(300)
        rig.move(1200, fix: false)
        rig.monitor.give(WatchdogFix(
            coordinate: WatchdogFixtures.origin, horizontalAccuracy: 10, timestamp: rig.clock.now.addingTimeInterval(-121)))
        #expect(rig.monitor.circles == circles)
        await rig.dog.notificationsSettled()
    }

    /// A probe that ends inconclusive sends the engine back to its zone sleep with a region backstop around the phone.
    @Test func anInconclusiveProbeLeavesACircleThatCanStillReport() async {
        let zone = ZoneCircle(centre: WatchdogFixtures.origin, radiusMetres: 1000)
        let rig = Rig(WatchdogEngineState(phase: .sleeping, sleepingCircles: [zone], sleepEvidence: Date.distantPast))
        rig.move(400, fix: false)
        #expect(rig.engine.causes == [.watchdogProbe])
        rig.monitor.give(WatchdogFix(
            coordinate: WatchdogFixtures.point(metresNorth: 400).coordinate, horizontalAccuracy: 100, timestamp: rig.clock.now))
        await settle("timer") { rig.clock.installed == 1 }
        rig.clock.advance(61)
        await settle("probe over") { rig.dog.recovery == nil }
        rig.move(1500)
        #expect(rig.engine.causes == [.watchdogProbe, .watchdog], "the missed zone exit still wakes the engine")
        await rig.dog.notificationsSettled()
    }
}
