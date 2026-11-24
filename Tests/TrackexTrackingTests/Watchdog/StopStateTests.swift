import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// B13-TABS fix round: the stopped episode Settings badges follows the engine's state, not only stored points.
@MainActor
@Suite struct StopStateTests {
    /// A re-arm inside a zone: the first inside fix puts the engine to sleep and stores no point. The healthy
    /// zone sleep closes the episode, so the badge and Fix clear.
    @Test func healthyZoneSleepAfterReArmClosesTheEpisode() async {
        let centre = FakeWatchdogCentre(), store = InMemoryWatchdogEpisodeStore()
        store.setStoppedEpisodeOpen(true)
        let dog = PhoneWatchdog(centre: centre, episode: store)
        var changes: [Bool] = []
        dog.onStoppedEpisodeChange = { changes.append($0) }
        #expect(await dog.handleTap(.notRunningWhileMoving) == .rearmTracking)
        #expect(dog.isStoppedEpisodeOpen)
        dog.trackingActivityChanged(.quiet(.zoneSleep))
        #expect(!dog.isStoppedEpisodeOpen)
        #expect(changes == [false])
        await dog.notificationsSettled()
        #expect(centre.removedIdentifiers.contains(WatchdogIdentifiers.stoppedAlert))
    }

    /// A pause is not proof that recording works: the episode stays open.
    @Test func pauseLeavesTheEpisodeOpen() {
        let store = InMemoryWatchdogEpisodeStore()
        store.setStoppedEpisodeOpen(true)
        let dog = PhoneWatchdog(centre: FakeWatchdogCentre(), episode: store)
        dog.trackingActivityChanged(.quiet(.pause))
        #expect(dog.isStoppedEpisodeOpen)
    }

    /// The R1 ten-minute alert fired with no region exit: with the engine idle and not asleep in a zone, the
    /// next foreground opens a stopped episode so Settings shows Stopped with Fix.
    @Test func firedSilentAlertWithIdleEngineOpensAnEpisode() async {
        let centre = FakeWatchdogCentre(), store = InMemoryWatchdogEpisodeStore()
        let dog = PhoneWatchdog(centre: centre, episode: store, engineState: { WatchdogEngineState(phase: .idle) })
        var changes: [Bool] = []
        dog.onStoppedEpisodeChange = { changes.append($0) }
        await dog.reconcileFiredSilentAlert()
        #expect(!dog.isStoppedEpisodeOpen, "nothing fired yet")
        centre.markFired(WatchdogIdentifiers.silentAlert)
        await dog.reconcileFiredSilentAlert()
        #expect(dog.isStoppedEpisodeOpen)
        #expect(changes == [true])
        // A recorded point ends it as usual.
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 0))
        #expect(!dog.isStoppedEpisodeOpen)
    }

    @Test(arguments: [WatchdogEngineState.Phase.sleeping, .awake, .settling])
    func firedSilentAlertWithEngineRunningOrAsleepOpensNothing(phase: WatchdogEngineState.Phase) async {
        let centre = FakeWatchdogCentre(), store = InMemoryWatchdogEpisodeStore()
        let dog = PhoneWatchdog(centre: centre, episode: store, engineState: { WatchdogEngineState(phase: phase) })
        centre.markFired(WatchdogIdentifiers.silentAlert)
        await dog.reconcileFiredSilentAlert()
        #expect(!dog.isStoppedEpisodeOpen)
    }

    @Test func firedSilentAlertAfterAnExplicitStopOpensNothing() async {
        let centre = FakeWatchdogCentre(), store = InMemoryWatchdogEpisodeStore()
        store.setStopPending(true)
        let dog = PhoneWatchdog(centre: centre, episode: store, engineState: { WatchdogEngineState(phase: .idle) })
        centre.markFired(WatchdogIdentifiers.silentAlert)
        await dog.reconcileFiredSilentAlert()
        #expect(!dog.isStoppedEpisodeOpen)
    }
}
