import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexTracking

@MainActor
@Suite struct WatchdogRecoveryTests {
    private let now = WatchdogFixtures.point(metresNorth: 0, at: 300).timestamp

    /// An exit with a fresh fix 500 m north of the origin.
    private var exit: WatchdogRegionExit {
        WatchdogRegionExit(
            circle: ZoneCircle(centre: WatchdogFixtures.origin, radiusMetres: 200),
            fix: WatchdogFix(
                coordinate: WatchdogFixtures.point(metresNorth: 500).coordinate, horizontalAccuracy: 10,
                timestamp: now.addingTimeInterval(-2)))
    }

    /// Counts restarts and answers as an engine that reopens.
    @MainActor
    private final class Restarts {
        var causes: [EngineRestartCause] = []
        var count: Int { causes.count }
        func restart(_ cause: EngineRestartCause) -> EngineRestartOutcome {
            causes.append(cause)
            return .reopening
        }
    }

    @Test(arguments: [0.0, 120.0])
    func recentPointSuppressesExit(age: TimeInterval) {
        let centre = FakeWatchdogCentre(), log = RecordingLog()
        let monitor = FakeWatchdogRegionMonitor(phone: WatchdogFixtures.origin)
        let restarts = Restarts(), date = now
        let dog = PhoneWatchdog(
            centre: centre, regionMonitor: monitor, recentPoint: { date.addingTimeInterval(-age) },
            engineState: { WatchdogEngineState(phase: .awake) }, restart: { restarts.restart($0) }, log: log, clock: { date })
        monitor.start { dog.regionDidExit($0) }
        monitor.monitor(exit.circle)
        monitor.move(to: WatchdogFixtures.point(metresNorth: 500).coordinate, fix: exit.fix)
        #expect(centre.scheduledIdentifiers.isEmpty)
        #expect(restarts.count == 0)
        #expect(monitor.circles.last?.centre == exit.fix?.coordinate)
        #expect(log.events.last?.fields["watchdog"] == .string("suppressed"))
        #expect(log.events.last?.fields["seconds_since_last_point"] == .double(age))
    }

    /// TRK-6: a running engine with no recent point is a silent stream, and is reopened.
    @Test func anAwakeEngineWithoutARecentPointIsReopened() {
        let log = RecordingLog(), date = now, restarts = Restarts(), clock = VirtualClock(now)
        let dog = PhoneWatchdog(
            centre: FakeWatchdogCentre(), recentPoint: { date.addingTimeInterval(-121) },
            engineState: { WatchdogEngineState(phase: .awake) }, restart: { restarts.restart($0) }, log: log,
            clock: { date }, wait: { try await clock.wait($0) })
        dog.regionDidExit(exit)
        #expect(restarts.causes == [.watchdog])
        #expect(log.events.last?.fields["watchdog"] == .string("restart"))
        #expect(log.events.last?.fields["action"] == .string("reopening"))
    }

    @Test func restartRecordsPointWithinGracePeriodSilently() async {
        let log = RecordingLog(), clock = VirtualClock(now), centre = FakeWatchdogCentre(clock: clock)
        let restarts = Restarts()
        let dog = PhoneWatchdog(
            centre: centre, restart: { restarts.restart($0) }, log: log, clock: { clock.now }, wait: { try await clock.wait($0) })
        dog.regionDidExit(exit)
        await settleTimer(1, clock, dog)
        #expect(centre.delivered.isEmpty)
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 550, at: 301))
        #expect(restarts.count == 1)
        #expect(log.events.last?.fields["watchdog"] == .string("self_restarted"))
        let distance = WatchdogGeometry.distance(exit.circle.centre, WatchdogFixtures.point(metresNorth: 550).coordinate)
        #expect(log.events.last?.fields["distance_m"] == .double(distance))
        clock.advance(61)
        await drainTasks()
        await dog.notificationsSettled()
        #expect(centre.standing.isEmpty, "the stored point took the scheduled alert back")
    }

    @Test func watchAndReplayedPointsCannotSatisfyRecovery() async {
        let clock = VirtualClock(now), centre = FakeWatchdogCentre(clock: clock)
        let old = WatchdogFixtures.point(metresNorth: 0), store = InMemoryWatchdogEpisodeStore()
        let dog = PhoneWatchdog(
            centre: centre, episode: store, recentPoint: { old.timestamp }, clock: { clock.now }, wait: { try await clock.wait($0) })
        dog.regionDidExit(exit)
        await settleTimer(1, clock, dog)
        var watch = WatchdogFixtures.point(metresNorth: 500, at: 301)
        watch.source = .watch
        await dog.didRecord(watch)
        await dog.didRecord(old)
        #expect(dog.recovery != nil, "neither ends the recovery")
        clock.advance(61)
        // The alert scheduled at the exit shows by itself; only the expiry opens the episode.
        await settle("expiry") { dog.recovery == nil }
        await dog.notificationsSettled()
        #expect(store.isStoppedEpisodeOpen())
        #expect(centre.delivered.map(\.reason) == [.notRunningWhileMoving])
    }

    @Test func failedRestartWaitsThenAlertsOnceAcrossExitsTapsAndRelaunches() async {
        let clock = VirtualClock(now), centre = FakeWatchdogCentre(clock: clock), date = now
        let store = InMemoryWatchdogEpisodeStore(), restarts = Restarts()
        let dog = PhoneWatchdog(
            centre: centre, episode: store, recentPoint: { date.addingTimeInterval(-121) },
            restart: { restarts.restart($0) }, clock: { clock.now }, wait: { try await clock.wait($0) })
        dog.regionDidExit(exit)
        await settleTimer(1, clock, dog)
        #expect(centre.delivered.isEmpty)
        dog.regionDidExit(exit) // Duplicate exit while recovery is in flight.
        #expect(restarts.count == 1)
        clock.advance(61)
        await settle("alert") { centre.delivered.count == 1 && store.isStoppedEpisodeOpen() }
        #expect(centre.delivered.map(\.title) == ["Tracking has stopped"])
        #expect(centre.delivered.first?.trigger == .after(seconds: 60), "scheduled at the exit")
        dog.regionDidExit(exit)
        #expect(restarts.count == 2, "an exit during the open episode retries")
        #expect(await dog.handleTap(.notRunningWhileMoving) == .rearmTracking)
        dog.regionDidExit(exit)
        let relaunched = PhoneWatchdog(centre: centre, episode: store, clock: { date }, wait: { _ in })
        await relaunched.appDidLaunch(authorization: .always)
        relaunched.regionDidExit(exit)
        await drainTasks()
        await dog.notificationsSettled()
        await relaunched.notificationsSettled()
        #expect(centre.scheduledIdentifiers == [WatchdogIdentifiers.stoppedAlert])
        #expect(clock.installed == 1, "retries start no timer")
        #expect(store.isStoppedEpisodeOpen())
    }

    @Test func recoveryWaitRunsInsideTheHeldBackgroundTime() async {
        let clock = VirtualClock(now), centre = FakeWatchdogCentre(clock: clock), date = now
        let held = Mutex([String]())
        let dog = PhoneWatchdog(
            centre: centre, recentPoint: { date.addingTimeInterval(-121) }, clock: { clock.now },
            wait: { try await clock.wait($0) },
            holdTime: { body in
                held.withLock { $0.append("begin") }
                await body()
                held.withLock { $0.append("end") }
            })
        dog.regionDidExit(exit)
        await settleTimer(1, clock, dog)
        #expect(held.withLock { $0 } == ["begin"])
        clock.advance(61)
        await settle("held time ended") { held.withLock { $0 } == ["begin", "end"] }
        await dog.notificationsSettled()
        #expect(centre.delivered.map(\.title) == ["Tracking has stopped"])
    }

    /// The first stored point of a process also takes back what an earlier one may have left scheduled.
    @Test func stoppedAlertIsRemovedOnceAndThenOnlyWhenItsEpisodeWasOpen() async {
        let centre = FakeWatchdogCentre(), store = InMemoryWatchdogEpisodeStore(), date = now
        let dog = PhoneWatchdog(centre: centre, episode: store, clock: { date }, wait: { _ in })
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 0))
        await dog.notificationsSettled()
        let removals = { centre.removedIdentifiers.filter { $0 == WatchdogIdentifiers.stoppedAlert }.count }
        #expect(removals() == 1)
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 1, at: 1))
        await dog.notificationsSettled()
        #expect(removals() == 1, "nothing is scheduled or open, so nothing is asked of the centre")
        store.setStoppedEpisodeOpen(true)
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 1, at: 2))
        await dog.notificationsSettled()
        #expect(removals() == 2)
        #expect(!store.isStoppedEpisodeOpen())
    }

    /// Build 13: the shell badges Settings from the episode, so every open and close is reported.
    @Test func episodeChangesReachTheShell() async {
        let clock = VirtualClock(now), centre = FakeWatchdogCentre(clock: clock), store = InMemoryWatchdogEpisodeStore()
        let dog = PhoneWatchdog(centre: centre, episode: store, clock: { clock.now }, wait: { try await clock.wait($0) })
        var changes: [Bool] = []
        dog.onStoppedEpisodeChange = { changes.append($0) }
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 0))
        dog.regionDidExit(exit)
        await settleTimer(1, clock, dog)
        clock.advance(61)
        await settle("episode open") { store.isStoppedEpisodeOpen() }
        #expect(dog.isStoppedEpisodeOpen)
        #expect(changes == [true])
        #expect(await dog.handleTap(.notRunningWhileMoving) == .rearmTracking)
        #expect(dog.isStoppedEpisodeOpen, "a tap retries; only a recorded point ends the stop")
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 500, at: 362))
        #expect(!dog.isStoppedEpisodeOpen)
        #expect(changes == [true, false])
    }

    @Test func newPhonePointEndsEpisodeButWatchAndOldPointsDoNot() async {
        let clock = VirtualClock(now), centre = FakeWatchdogCentre(clock: clock), store = InMemoryWatchdogEpisodeStore()
        let dog = PhoneWatchdog(centre: centre, episode: store, clock: { clock.now }, wait: { try await clock.wait($0) })
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 0))
        dog.regionDidExit(exit)
        await settleTimer(1, clock, dog)
        clock.advance(61)
        await settle("episode open") { store.isStoppedEpisodeOpen() }
        await dog.notificationsSettled()
        #expect(centre.delivered.count == 1)
        var watch = WatchdogFixtures.point(metresNorth: 500, at: 400)
        watch.source = .watch
        await dog.didRecord(watch)
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 500, at: -1))
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 0))
        #expect(store.isStoppedEpisodeOpen())
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 500, at: 362))
        #expect(!store.isStoppedEpisodeOpen())
        await dog.notificationsSettled()
        #expect(centre.delivered.isEmpty)
        clock.advance(200)
        dog.regionDidExit(exit)
        await settleTimer(2, clock, dog)
        clock.advance(61)
        await settle("second alert") { centre.delivered.count == 1 && store.isStoppedEpisodeOpen() }
        #expect(centre.scheduledIdentifiers.count == 2)
    }

    @Test func replayedPointAfterRelaunchDoesNotEndStoppedEpisode() async {
        let centre = FakeWatchdogCentre(), store = InMemoryWatchdogEpisodeStore()
        let old = WatchdogFixtures.point(metresNorth: 0), date = now
        store.setStoppedEpisodeOpen(true)
        let dog = PhoneWatchdog(
            centre: centre, episode: store, recentPoint: { old.timestamp }, clock: { date }, wait: { _ in })
        await dog.didRecord(old)
        #expect(store.isStoppedEpisodeOpen())
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 1, at: 1))
        #expect(!store.isStoppedEpisodeOpen())
    }

    @Test func build3PendingAndDeliveredLeftoversAreRemovedOnEveryLaunch() async {
        let centre = FakeWatchdogCentre(), store = InMemoryWatchdogEpisodeStore()
        let dog = PhoneWatchdog(centre: centre, episode: store)
        for authorization in [LocationAuthorization.always, .denied, .denied] {
            centre.seedLegacy()
            await dog.appDidLaunch(authorization: authorization)
            #expect(centre.pending(WatchdogIdentifiers.leaveCircle) == nil)
            #expect(!centre.delivered.contains { $0.identifier == WatchdogIdentifiers.leaveCircle })
        }
        #expect(centre.scheduledIdentifiers == [WatchdogIdentifiers.locationAlert])
    }

    @Test func stoppedEpisodePersistsInUserDefaultsIndependentlyOfLocationEpisode() throws {
        let suite = "trackex.watchdog.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = UserDefaultsWatchdogEpisodeStore(defaults: defaults)
        first.setStoppedEpisodeOpen(true)
        let second = UserDefaultsWatchdogEpisodeStore(defaults: defaults)
        #expect(second.isStoppedEpisodeOpen())
        #expect(!second.isLocationEpisodeOpen())
        second.setLocationEpisodeOpen(true)
        second.setStoppedEpisodeOpen(false)
        #expect(first.isLocationEpisodeOpen())
        #expect(!first.isStoppedEpisodeOpen())
    }

    @Test func phonePointsMoveOnlyTheRegionWithClampedRadius() async {
        for (setting, expected) in [(nil, 300), (450, 450), (1, 10), (99_999, 5000)] as [(Double?, Double)] {
            let centre = FakeWatchdogCentre(), monitor = FakeWatchdogRegionMonitor()
            let dog = PhoneWatchdog(centre: centre, settings: FixedRadius(value: setting), regionMonitor: monitor)
            await dog.didRecord(WatchdogFixtures.point(metresNorth: 0, at: 100))
            #expect(monitor.circles.last?.radiusMetres == expected)
            let before = monitor.circles
            await dog.didRecord(WatchdogFixtures.point(metresNorth: 0.1, at: 101))
            await dog.didRecord(WatchdogFixtures.point(metresNorth: 1000, at: 50))
            var watch = WatchdogFixtures.point(metresNorth: 1000, at: 200)
            watch.source = .watch
            await dog.didRecord(watch)
            #expect(monitor.circles == before)
            await dog.didRecord(WatchdogFixtures.point(metresNorth: 6000, at: 200))
            #expect(monitor.circles.count == 2)
            #expect(centre.scheduledIdentifiers.isEmpty)
        }
    }
}

/// Issue #39: retries after a failed stopped-alert add, and the exit classification (kept apart for the suite body length).
extension WatchdogRecoveryTests {
    /// Issue #39: a failed add closes the episode, so the next qualifying exit for the same recording gets a
    /// new deadline and alert; a delivered alert stays deduplicated.
    @Test func aFailedStoppedAlertAddIsRetriedOnTheNextExit() async {
        let clock = VirtualClock(now), centre = FakeWatchdogCentre(clock: clock), date = now, log = RecordingLog()
        let store = InMemoryWatchdogEpisodeStore(), restarts = Restarts()
        let dog = PhoneWatchdog(
            centre: centre, episode: store, recentPoint: { date.addingTimeInterval(-121) },
            restart: { restarts.restart($0) }, log: log, clock: { clock.now }, wait: { try await clock.wait($0) })
        // Both the add at the exit and the expiry's own are refused.
        centre.failNextAdds(2)
        dog.regionDidExit(exit)
        await settleTimer(1, clock, dog)
        clock.advance(61)
        await settle("failed add retired") { log.names.contains("alert_retired") }
        await dog.notificationsSettled()
        #expect(centre.delivered.isEmpty)
        #expect(!store.isStoppedEpisodeOpen())
        dog.regionDidExit(exit)
        await settleTimer(2, clock, dog)
        clock.advance(61)
        await settle("alert") { centre.delivered.count == 1 && store.isStoppedEpisodeOpen() }
        await dog.notificationsSettled()
        dog.regionDidExit(exit)
        await drainTasks()
        await dog.notificationsSettled()
        #expect(clock.installed == 2, "a delivered alert's episode retries without a timer")
        #expect(centre.scheduledIdentifiers == [WatchdogIdentifiers.stoppedAlert])
        #expect(restarts.count == 3)
    }

    /// The engine's recording generation as a test sets it.
    @MainActor
    private final class Generation {
        var value = 0
    }

    /// Issue #39: a failed add that returns after a newer recording's episode opened leaves that episode open.
    @Test func aLateFailedAddCannotCloseANewerRecordingsEpisode() async {
        let clock = VirtualClock(now), centre = GatedWatchdogCentre(clock: clock), date = now
        let store = InMemoryWatchdogEpisodeStore(), generation = Generation()
        let dog = PhoneWatchdog(
            centre: centre, episode: store, recentPoint: { date.addingTimeInterval(-121) },
            engineState: { WatchdogEngineState(phase: .awake, generation: generation.value) },
            restart: { _ in .reopening }, clock: { clock.now }, wait: { try await clock.wait($0) })
        centre.base.failNextAdds(2)
        dog.regionDidExit(exit)
        await settleTimer(1, clock, dog)
        centre.holdAfterAdd()
        clock.advance(61)
        await settle("failed add held") { centre.isHeld }
        centre.stopHolding()
        generation.value = 1
        dog.regionDidExit(exit)
        await settle("second timer") { clock.installed == 2 }
        clock.advance(61)
        await settle("newer episode opened") { dog.episodeOwner == 1 }
        centre.release()
        await dog.notificationsSettled()
        #expect(store.isStoppedEpisodeOpen())
        #expect(dog.episodeOwner == 1)
        #expect(centre.delivered.map(\.identifier) == [WatchdogIdentifiers.stoppedAlert])
    }

    @Test func exitClassificationUsesFreshnessAndAccuracy() {
        let circle = ZoneCircle(centre: WatchdogFixtures.origin, radiusMetres: 200)
        func fix(_ north: Double, accuracy: Double = 10, age: TimeInterval = 0) -> WatchdogFix {
            WatchdogFix(coordinate: WatchdogFixtures.point(metresNorth: north).coordinate, horizontalAccuracy: accuracy,
                        timestamp: now.addingTimeInterval(-age))
        }
        #expect(PhoneWatchdog.classify(fix(500), against: [circle], now: now) == .outside)
        #expect(PhoneWatchdog.classify(fix(500, age: 121), against: [circle], now: now) == .unknown)
        #expect(PhoneWatchdog.classify(fix(500, age: 120), against: [circle], now: now) == .outside)
        #expect(PhoneWatchdog.classify(fix(205, accuracy: 10), against: [circle], now: now) == .unknown)
        #expect(PhoneWatchdog.classify(fix(100, accuracy: 10), against: [circle], now: now) == .inside)
        #expect(PhoneWatchdog.classify(fix(195, accuracy: 10), against: [circle], now: now) == .unknown)
        #expect(PhoneWatchdog.classify(nil, against: [circle], now: now) == .unknown)
        #expect(PhoneWatchdog.classify(fix(500, accuracy: -1), against: [circle], now: now) == .unknown)
    }
}

extension WatchdogRecoveryTests {
    /// The drain of a stream that gave up can still store the fix its filter held back: recording is no less dead.
    @Test func aHeldFixFromBeforeTheExitLeavesTheEpisodeOpen() async {
        let clock = VirtualClock(now), centre = FakeWatchdogCentre(clock: clock), date = now
        let store = InMemoryWatchdogEpisodeStore(), restarts = Restarts()
        let dog = PhoneWatchdog(
            centre: centre, episode: store, recentPoint: { date.addingTimeInterval(-200) },
            restart: { restarts.restart($0) }, clock: { clock.now }, wait: { try await clock.wait($0) })
        dog.regionDidExit(exit)
        await settleTimer(1, clock, dog)
        clock.advance(61)
        await settle("alert") { centre.delivered.count == 1 && store.isStoppedEpisodeOpen() }

        await dog.didRecord(WatchdogFixtures.point(metresNorth: 0, at: 110))
        await dog.notificationsSettled()
        #expect(store.isStoppedEpisodeOpen())
        #expect(centre.delivered.count == 1)

        await dog.didRecord(WatchdogFixtures.point(metresNorth: 500, at: 362))
        await dog.notificationsSettled()
        #expect(!store.isStoppedEpisodeOpen())
    }
}
