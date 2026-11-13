import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexTracking

@Suite struct WatchdogTests {
    private func make(radius: Double? = nil) -> (PhoneWatchdog, FakeWatchdogCentre) {
        let centre = FakeWatchdogCentre()
        return (PhoneWatchdog(centre: centre, settings: FixedRadius(value: radius)), centre)
    }

    @Test(arguments: [
        (LocationAuthorization.denied, WatchdogReason.locationOff),
        (.whenInUse, .locationDowngraded),
        (.reducedAccuracy, .locationDowngraded)
    ])
    func locationFailureGivesOneNotification(authorization: LocationAuthorization, reason: WatchdogReason) async {
        let (dog, centre) = make()
        await dog.appDidLaunch(authorization: authorization)
        #expect(centre.delivered.map(\.reason) == [reason])
        #expect(centre.delivered.first?.identifier == WatchdogIdentifiers.locationAlert)
    }

    @Test func repeatedLaunchesInOneEpisodeGiveNone() async {
        let (dog, centre) = make()
        await dog.appDidLaunch(authorization: .denied)
        await dog.appDidLaunch(authorization: .denied)
        await dog.appDidLaunch(authorization: .whenInUse)
        #expect(centre.scheduledIdentifiers.count == 1)
    }

    @Test func secondProcessOverSameStateGivesNoSecondAlert() async {
        let centre = FakeWatchdogCentre()
        let store = InMemoryWatchdogEpisodeStore()
        await PhoneWatchdog(centre: centre, episode: store).appDidLaunch(authorization: .denied)
        await PhoneWatchdog(centre: centre, episode: store).appDidLaunch(authorization: .denied)
        #expect(centre.scheduledIdentifiers.count == 1)
    }

    @Test func laterProcessRemovesStaleAlertWhenLocationRestored() async {
        let centre = FakeWatchdogCentre()
        let store = InMemoryWatchdogEpisodeStore()
        await PhoneWatchdog(centre: centre, episode: store).appDidLaunch(authorization: .whenInUse)
        #expect(centre.delivered.count == 1)
        await PhoneWatchdog(centre: centre, episode: store).appDidLaunch(authorization: .always)
        #expect(centre.delivered.isEmpty)
        await PhoneWatchdog(centre: centre, episode: store).appDidLaunch(authorization: .denied)
        #expect(centre.delivered.count == 1)
    }

    @Test func userDefaultsStorePersistsAcrossInstances() throws {
        let suite = "trackex.watchdog.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(!UserDefaultsWatchdogEpisodeStore(defaults: defaults).isLocationEpisodeOpen())
        UserDefaultsWatchdogEpisodeStore(defaults: defaults).setLocationEpisodeOpen(true)
        #expect(UserDefaultsWatchdogEpisodeStore(defaults: defaults).isLocationEpisodeOpen())
    }

    @Test func watchAndOlderPointsDoNotMoveTheCircle() async {
        let (dog, centre) = make(radius: 200)
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 0, at: 100))
        let before = centre.pending(WatchdogIdentifiers.leaveCircle)
        var watch = WatchdogFixtures.point(metresNorth: 1000, at: 200)
        watch.source = .watch
        await dog.didRecord(watch)
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 1000, at: 50))
        #expect(centre.pending(WatchdogIdentifiers.leaveCircle) == before)
    }

    @Test func alwaysAndNotDeterminedGiveNone() async {
        let (dog, centre) = make()
        await dog.appDidLaunch(authorization: .always)
        await dog.appDidLaunch(authorization: .notDetermined)
        #expect(centre.scheduledIdentifiers.isEmpty)
    }

    @Test func restoredLocationEndsEpisodeAndRemovesAlert() async {
        let (dog, centre) = make()
        await dog.appDidLaunch(authorization: .denied)
        await dog.appDidLaunch(authorization: .always)
        #expect(centre.delivered.isEmpty)
        await dog.appDidLaunch(authorization: .denied)
        #expect(centre.delivered.count == 1)
        #expect(centre.scheduledIdentifiers.count == 2)
    }

    @Test func tapOnLocationAlertOpensSettingsAndEndsEpisode() async {
        let (dog, centre) = make()
        await dog.appDidLaunch(authorization: .whenInUse)
        let action = await dog.handleTap(.locationDowngraded)
        #expect(action == .openLocationSettings)
        #expect(centre.delivered.isEmpty)
        await dog.appDidLaunch(authorization: .whenInUse)
        #expect(centre.delivered.count == 1)
    }

    @Test func tapOnStoppedAlertRearmsTracking() async {
        let (dog, centre) = make(radius: 200)
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 0))
        centre.moveDevice(to: WatchdogFixtures.point(metresNorth: 500).coordinate)
        #expect(centre.delivered.map(\.reason) == [.notRunningWhileMoving])
        let action = await dog.handleTap(.notRunningWhileMoving)
        #expect(action == .rearmTracking)
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 500))
        #expect(centre.pending(WatchdogIdentifiers.leaveCircle) != nil)
    }

    @Test func movingAwayWithoutRecordingGivesOneNotification() async {
        let (dog, centre) = make(radius: 200)
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 0))
        centre.moveDevice(to: WatchdogFixtures.point(metresNorth: 150).coordinate)
        #expect(centre.delivered.isEmpty)
        centre.moveDevice(to: WatchdogFixtures.point(metresNorth: 300).coordinate)
        centre.moveDevice(to: WatchdogFixtures.point(metresNorth: 900).coordinate)
        #expect(centre.delivered.count == 1)
    }

    @Test func stillPeriodGivesNone() async {
        let (dog, centre) = make(radius: 200)
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 0))
        for minute in 1...2000 {
            await dog.didRecord(WatchdogFixtures.point(metresNorth: Double(minute % 3), at: Double(minute) * 60))
            centre.moveDevice(to: WatchdogFixtures.point(metresNorth: 2).coordinate)
        }
        #expect(centre.delivered.isEmpty)
        #expect(centre.scheduledIdentifiers.count == 1)
    }

    @Test func recordingWhileMovingKeepsTriggerAheadOfDevice() async {
        let (dog, centre) = make(radius: 200)
        for step in 0...100 {
            let point = WatchdogFixtures.point(metresNorth: Double(step) * 50, at: Double(step) * 10)
            await dog.didRecord(point)
            centre.moveDevice(to: point.coordinate)
            guard case .leavingCircle(let circle)? = centre.pending(WatchdogIdentifiers.leaveCircle)?.trigger else {
                Issue.record("no trigger at step \(step)")
                return
            }
            #expect(WatchdogGeometry.distance(circle.centre, point.coordinate) < circle.radiusMetres)
        }
        #expect(centre.delivered.isEmpty)
    }

    @Test func radiusComesFromSettingAndIsClamped() async {
        for (setting, expected) in [(nil, WatchdogDefaults.leaveRadiusMetres), (450, 450), (1, 10), (99_999, 5000)] as [(Double?, Double)] {
            let (dog, centre) = make(radius: setting)
            await dog.didRecord(WatchdogFixtures.point(metresNorth: 0))
            guard case .leavingCircle(let circle)? = centre.pending(WatchdogIdentifiers.leaveCircle)?.trigger else {
                Issue.record("no trigger")
                return
            }
            #expect(circle.radiusMetres == expected)
        }
    }

    @Test func schedulesNoOtherIdentifier() async {
        let (dog, centre) = make()
        await dog.appDidLaunch(authorization: .denied)
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 0))
        await dog.didRecord(WatchdogFixtures.point(metresNorth: 400))
        _ = await dog.handleTap(.locationOff)
        _ = await dog.handleTap(.notRunningWhileMoving)
        #expect(Set(centre.scheduledIdentifiers).isSubset(of: WatchdogIdentifiers.all))
    }

    @Test func diagnosticsRecordsAlertAndRearmWithFakeClock() async {
        let log = RecordingLog()
        let now = Date(timeIntervalSince1970: 42)
        let dog = PhoneWatchdog(centre: FakeWatchdogCentre(), log: log, clock: { now })
        await dog.appDidLaunch(authorization: .denied)
        _ = await dog.handleTap(.locationOff)
        #expect(log.events.map(\.kind) == [.alert, .rearm])
        #expect(log.events.allSatisfy { $0.time == now })
    }
}

final class RecordingLog: DiagnosticsLog {
    private let store = Mutex<[DiagnosticsEvent]>([])
    var events: [DiagnosticsEvent] { store.withLock { $0 } }
    func record(_ event: DiagnosticsEvent) { store.withLock { $0.append(event) } }
}
