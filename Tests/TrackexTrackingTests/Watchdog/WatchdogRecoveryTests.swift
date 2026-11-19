import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexTracking

@MainActor
@Suite struct WatchdogRecoveryTests {
    private let now = WatchdogFixtures.point(metresNorth: 0, at: 300).timestamp

    private var exit: WatchdogRegionExit {
        WatchdogRegionExit(
            circle: ZoneCircle(centre: WatchdogFixtures.origin, radiusMetres: 200),
            coordinate: WatchdogFixtures.point(metresNorth: 500).coordinate)
    }

    @Test(arguments: [0.0, 120.0])
    func recentPointSuppressesExit(age: TimeInterval) async {
        let centre = FakeWatchdogCentre(), monitor = FakeWatchdogRegionMonitor(), log = RecordingLog()
        let restarts = Mutex(0), date = now
        let dog = PhoneWatchdog(
            centre: centre, regionMonitor: monitor, recentPoint: { date.addingTimeInterval(-age) },
            restart: { restarts.withLock { $0 += 1 } }, log: log, clock: { date }, wait: { _ in })
        monitor.start { await dog.regionDidExit($0) }
        await monitor.exit(exit)
        #expect(centre.scheduledIdentifiers.isEmpty)
        #expect(restarts.withLock { $0 } == 0)
        #expect(monitor.circles.last?.centre == exit.coordinate)
        #expect(log.events.last?.fields["watchdog"] == .string("suppressed"))
        #expect(log.events.last?.fields["seconds_since_last_point"] == .double(age))
    }

    @Test func runningEngineWithoutRecentPointIsSilent() async {
        let centre = FakeWatchdogCentre(), log = RecordingLog(), date = now
        let restarts = Mutex(0)
        let dog = PhoneWatchdog(
            centre: centre, engineRunning: { true }, restart: { restarts.withLock { $0 += 1 } },
            log: log, clock: { date }, wait: { _ in })
        await dog.regionDidExit(exit)
        #expect(centre.delivered.isEmpty)
        #expect(restarts.withLock { $0 } == 0)
        #expect(log.events.last?.fields["watchdog"] == .string("suppressed"))
    }

    @Test func restartRecordsPointWithinGracePeriodSilently() async {
        let centre = FakeWatchdogCentre(), log = RecordingLog(), delay = WatchdogDelay(), date = now
        let restarts = Mutex(0)
        let dog = PhoneWatchdog(
            centre: centre, restart: { restarts.withLock { $0 += 1 } }, log: log,
            clock: { date }, wait: { try await delay.wait($0) })
        let task = Task { await dog.regionDidExit(exit) }
        await settle { await delay.durations == [.seconds(60)] }
        #expect(centre.delivered.isEmpty)
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 550, at: 301))
        await task.value
        #expect(restarts.withLock { $0 } == 1)
        #expect(centre.scheduledIdentifiers.isEmpty)
        #expect(log.events.last?.fields["watchdog"] == .string("self_restarted"))
        let distance = WatchdogGeometry.distance(exit.circle.centre, WatchdogFixtures.point(metresNorth: 550).coordinate)
        #expect(log.events.last?.fields["distance_m"] == .double(distance))
        await delay.expire()
        #expect(centre.delivered.isEmpty)
    }

    @Test func pointCommittedDuringRestartDoesNotStartAWaitOrAlert() async {
        let centre = FakeWatchdogCentre(), log = RecordingLog(), date = now
        let target = Mutex<PhoneWatchdog?>(nil), waits = Mutex(0)
        let dog = PhoneWatchdog(
            centre: centre, restart: {
                let dog = target.withLock { $0 }
                await dog?.didRecord(WatchdogFixtures.point(metresNorth: 500, at: 301))
            }, log: log, clock: { date }, wait: { _ in waits.withLock { $0 += 1 } })
        target.withLock { $0 = dog }
        await dog.regionDidExit(exit)
        target.withLock { $0 = nil }
        #expect(waits.withLock { $0 } == 0)
        #expect(centre.delivered.isEmpty)
        #expect(log.events.last?.fields["watchdog"] == .string("self_restarted"))
    }

    @Test func watchAndReplayedPointsCannotSatisfyRecovery() async {
        let centre = FakeWatchdogCentre(), delay = WatchdogDelay(), date = now
        let old = WatchdogFixtures.point(metresNorth: 0)
        let dog = PhoneWatchdog(
            centre: centre, recentPoint: { old.timestamp }, clock: { date }, wait: { try await delay.wait($0) })
        let task = Task { await dog.regionDidExit(exit) }
        await settle { await delay.durations == [.seconds(60)] }
        var watch = WatchdogFixtures.point(metresNorth: 500, at: 301)
        watch.source = .watch
        await dog.didRecord(watch)
        await dog.didRecord(old)
        await delay.expire()
        await task.value
        #expect(centre.delivered.map(\.reason) == [.notRunningWhileMoving])
    }

    @Test func failedRestartWaitsThenAlertsOnceAcrossExitsTapsAndRelaunches() async {
        let centre = FakeWatchdogCentre(), delay = WatchdogDelay(), date = now
        let store = InMemoryWatchdogEpisodeStore(), restarts = Mutex(0)
        let dog = PhoneWatchdog(
            centre: centre, episode: store, recentPoint: { date.addingTimeInterval(-121) },
            restart: { restarts.withLock { $0 += 1 } }, clock: { date }, wait: { try await delay.wait($0) })
        let task = Task { await dog.regionDidExit(exit) }
        await settle { await delay.durations == [.seconds(60)] }
        #expect(centre.delivered.isEmpty)
        await dog.regionDidExit(exit) // Duplicate exit while recovery is in flight.
        #expect(restarts.withLock { $0 } == 1)
        await delay.expire()
        await task.value
        #expect(centre.delivered.map(\.title) == ["Tracking has stopped"])
        #expect(centre.delivered.first?.trigger == .immediate)
        await dog.regionDidExit(exit)
        #expect(await dog.handleTap(.notRunningWhileMoving) == .rearmTracking)
        await dog.regionDidExit(exit)
        let relaunched = PhoneWatchdog(centre: centre, episode: store, clock: { date }, wait: { _ in })
        await relaunched.appDidLaunch(authorization: .always)
        await relaunched.regionDidExit(exit)
        #expect(centre.scheduledIdentifiers == [WatchdogIdentifiers.stoppedAlert])
        #expect(store.isStoppedEpisodeOpen())
    }

    @Test func recoveryWaitRunsInsideTheHeldBackgroundTime() async {
        let centre = FakeWatchdogCentre(), delay = WatchdogDelay(), date = now
        let held = Mutex([String]())
        let dog = PhoneWatchdog(
            centre: centre, recentPoint: { date.addingTimeInterval(-121) }, clock: { date },
            wait: { try await delay.wait($0) },
            holdTime: { body in
                held.withLock { $0.append("begin") }
                await body()
                held.withLock { $0.append("end") }
            })
        let task = Task { await dog.regionDidExit(exit) }
        await settle { await delay.durations == [.seconds(60)] }
        #expect(held.withLock { $0 } == ["begin"])
        await delay.expire()
        await task.value
        #expect(held.withLock { $0 } == ["begin", "end"])
        #expect(centre.delivered.map(\.title) == ["Tracking has stopped"])
    }

    @Test func stoppedAlertIsRemovedOnlyWhenItsEpisodeWasOpen() async {
        let centre = FakeWatchdogCentre(), store = InMemoryWatchdogEpisodeStore(), date = now
        let dog = PhoneWatchdog(centre: centre, episode: store, clock: { date }, wait: { _ in })
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 0))
        #expect(!centre.removedIdentifiers.contains(WatchdogIdentifiers.stoppedAlert))
        store.setStoppedEpisodeOpen(true)
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 1, at: 1))
        #expect(centre.removedIdentifiers.filter { $0 == WatchdogIdentifiers.stoppedAlert }.count == 1)
        #expect(!store.isStoppedEpisodeOpen())
    }

    @Test func newPhonePointEndsEpisodeButWatchAndOldPointsDoNot() async {
        let centre = FakeWatchdogCentre(), date = now, store = InMemoryWatchdogEpisodeStore()
        let dog = PhoneWatchdog(centre: centre, episode: store, clock: { date }, wait: { _ in })
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 0))
        await dog.regionDidExit(exit)
        #expect(store.isStoppedEpisodeOpen())
        var watch = WatchdogFixtures.point(metresNorth: 500, at: 400)
        watch.source = .watch
        await dog.didRecord(watch)
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 500, at: -1))
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 0))
        #expect(store.isStoppedEpisodeOpen())
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 500, at: 1))
        #expect(!store.isStoppedEpisodeOpen())
        #expect(centre.delivered.isEmpty)
        await dog.regionDidExit(exit)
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

    private func settle(_ condition: () async -> Bool) async {
        for _ in 0..<10_000 {
            if await condition() { return }
            await Task.yield()
        }
        Issue.record("Watchdog did not enter its recovery wait")
    }
}
