import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// The "Tracking has stopped" alert is scheduled at the exit, so it comes although iOS suspended the app before the
/// grace period was over.
@MainActor
@Suite struct StoppedAlertTests {
    private struct Rig {
        let dog: PhoneWatchdog
        let centre: FakeWatchdogCentre
        let clock: VirtualClock
        let episode: InMemoryWatchdogEpisodeStore
        var stands: Bool { centre.standing.contains(WatchdogIdentifiers.stoppedAlert) }
    }

    /// `suspended`: the process never gets to run its own timer.
    private func make(suspended: Bool, centre earlier: FakeWatchdogCentre? = nil) -> Rig {
        let clock = VirtualClock(WatchdogFixtures.point(metresNorth: 0, at: 300).timestamp)
        let centre = earlier ?? FakeWatchdogCentre(clock: clock), episode = InMemoryWatchdogEpisodeStore()
        let dog = PhoneWatchdog(
            centre: centre, episode: episode, recentPoint: { WatchdogFixtures.point(metresNorth: 0).timestamp },
            engineState: { WatchdogEngineState(phase: .awake) }, restart: { _ in .reopening }, clock: { clock.now },
            wait: { duration in
                if suspended { try await Task.sleep(for: .seconds(3600)) } else { try await clock.wait(duration) }
            })
        return Rig(dog: dog, centre: centre, clock: clock, episode: episode)
    }

    private func exit(_ rig: Rig) async {
        rig.dog.regionDidExit(WatchdogRegionExit(
            circle: ZoneCircle(centre: WatchdogFixtures.origin, radiusMetres: 300),
            fix: WatchdogFix(
                coordinate: WatchdogFixtures.point(metresNorth: 500).coordinate, horizontalAccuracy: 10, timestamp: rig.clock.now)))
        await rig.dog.notificationsSettled()
    }

    @Test func aSuspendedAppStillAlertsAfterTheGracePeriod() async {
        let rig = make(suspended: true)
        await exit(rig)
        rig.clock.advance(59)
        #expect(rig.centre.delivered.isEmpty)
        rig.clock.advance(1)
        #expect(rig.centre.delivered.map(\.title) == ["Tracking has stopped"])
        rig.dog.endRecovery()
    }

    enum End: CaseIterable { case point, zoneSleep, stop, engineStop }

    @Test(arguments: End.allCases)
    func whatEndsTheRecoveryTakesTheScheduledAlertBack(end: End) async {
        let rig = make(suspended: true)
        await exit(rig)
        #expect(rig.stands)
        switch end {
        case .point: rig.dog.recordedPhoneFix(WatchdogFixtures.point(metresNorth: 550, at: 301))
        case .zoneSleep: rig.dog.trackingActivityChanged(.quiet(.zoneSleep))
        case .stop: await rig.dog.trackingStopped().value
        case .engineStop: rig.dog.trackingActivityChanged(.quiet(.stop))
        }
        await rig.dog.notificationsSettled()
        #expect(!rig.stands)
        rig.dog.endRecovery()
    }

    @Test func aPauseOrAnOlderPointLeavesItScheduled() async {
        let rig = make(suspended: true)
        await exit(rig)
        rig.dog.trackingActivityChanged(.quiet(.pause))
        rig.dog.recordedPhoneFix(WatchdogFixtures.point(metresNorth: 100, at: 290))
        await rig.dog.notificationsSettled()
        #expect(rig.stands, "neither proves that recording works again")
        rig.dog.endRecovery()
    }

    /// The suspended app wakes an hour later and its expiry runs: the alert is already out, so the episode opens
    /// and nothing is posted a second time.
    @Test func aLateExpiryOpensTheEpisodeWithoutASecondAlert() async {
        let rig = make(suspended: false)
        await exit(rig)
        await settle("timer") { rig.clock.installed == 1 }
        rig.clock.advance(3600)
        await settle("episode opened") { rig.episode.isStoppedEpisodeOpen() }
        await rig.dog.notificationsSettled()
        #expect(rig.centre.scheduledIdentifiers == [WatchdogIdentifiers.stoppedAlert])
        #expect(rig.centre.delivered.count == 1)
    }

    /// The owner taps the alert before the expiry of the suspended app has run: the tap opens the episode, and the
    /// expiry that follows does not alert again.
    @Test func aTapBeforeTheLateExpirySettlesTheRecovery() async {
        let rig = make(suspended: true)
        await exit(rig)
        rig.clock.advance(120)
        #expect(await rig.dog.handleTap(.notRunningWhileMoving) == .rearmTracking)
        #expect(rig.dog.recovery == nil)
        #expect(rig.episode.isStoppedEpisodeOpen(), "only a stored point ends the stop")
        await rig.dog.notificationsSettled()
        #expect(!rig.stands)
    }

    /// The process that scheduled the alert was ended; the next one records again and takes it back.
    @Test func theFirstStoredPointTakesBackAnAlertAnEarlierProcessLeft() async {
        let earlier = make(suspended: true)
        await exit(earlier)
        let rig = make(suspended: true, centre: earlier.centre)
        await rig.dog.appDidLaunch(authorization: .always)
        await rig.dog.notificationsSettled()
        #expect(rig.stands, "a launch alone proves nothing")
        rig.dog.recordedPhoneFix(WatchdogFixtures.point(metresNorth: 600, at: 330))
        await rig.dog.notificationsSettled()
        #expect(!rig.stands)
        earlier.dog.endRecovery()
    }

    /// Nothing can be saved while the store does not open: one alert stands, however often the open is tried again.
    @Test func theStoreAlertIsPostedOnceAndTakenBackWhenTheStoreOpens() async {
        let centre = FakeWatchdogCentre(), alert = StoreOpenAlert(centre: centre)
        await alert.schedule()
        #expect(centre.delivered.map(\.title) == ["Trackex cannot save"])
        #expect(centre.delivered.first?.reason == nil, "a tap opens the app and re-arms nothing")
        centre.markFired(WatchdogIdentifiers.storeAlert)
        await alert.schedule()
        #expect(centre.scheduledIdentifiers == [WatchdogIdentifiers.storeAlert])
        await alert.remove()
        #expect(centre.standing.isEmpty)
        // The next failure is a new one: the alert it took back no longer holds it off.
        #expect(await alert.schedule() == .scheduled(alertSetting: nil))
        #expect(centre.standing == [WatchdogIdentifiers.storeAlert])
        #expect(centre.scheduledIdentifiers.count == 2)
    }

    /// The fake centre itself: an alert is pending until its time and delivered from then on, and a removal ends both,
    /// so the next one starts afresh.
    @Test func theFakeCentreKeepsPendingAndDeliveredAlertsApart() async {
        let clock = VirtualClock(Date(timeIntervalSince1970: 1_000_000)), centre = FakeWatchdogCentre(clock: clock)
        let id = WatchdogIdentifiers.silentAlert
        for _ in 0..<2 {
            await centre.schedule(PhoneWatchdog.silentNotification)
            clock.advance(PhoneWatchdog.silentSeconds - 1)
            #expect(centre.pending(id) != nil)
            #expect(centre.delivered.isEmpty)
            #expect(await centre.isDelivered(id) == false)
            clock.advance(1)
            #expect(centre.pending(id) == nil)
            #expect(centre.delivered.map(\.identifier) == [id])
            #expect(await centre.isDelivered(id) == true)
            centre.markFired(id)
            await centre.remove(identifiers: [id])
            #expect(centre.standing.isEmpty)
            #expect(await centre.isDelivered(id) == false)
        }
    }
}
