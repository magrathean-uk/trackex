import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexTracking

@MainActor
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
