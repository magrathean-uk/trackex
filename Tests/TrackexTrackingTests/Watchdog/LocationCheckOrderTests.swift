import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexTracking

/// Two Location checks overlap in the notification clean-up each starts with, or in the removal of an alert: the
/// one that resumes last must not undo what the current authorisation asks for.
@MainActor
@Suite struct LocationCheckOrderTests {
    /// The current authorisation as a test sets it; nil when the shell cannot tell.
    final class Access {
        var value: LocationAuthorization?
    }

    @MainActor
    struct Rig {
        let dog: PhoneWatchdog
        let centre = HeldRemovalCentre()
        let access = Access()

        init() {
            let access = access
            dog = PhoneWatchdog(centre: centre, currentAuthorization: { access.value })
        }

        var alerts: Int {
            centre.base.delivered.filter { $0.identifier == WatchdogIdentifiers.locationAlert }.count
        }
        var adds: Int { centre.base.scheduledIdentifiers.filter { $0 == WatchdogIdentifiers.locationAlert }.count }

        /// Runs a check for `older`, held in its first clean-up, past a whole check for `newer`.
        func overlap(_ older: LocationAuthorization, _ newer: LocationAuthorization, readable: Bool) async {
            access.value = readable ? older : nil
            centre.hold(WatchdogIdentifiers.leaveCircle)
            let dog = dog
            let held = Task { await dog.checkLocationAccess(older, trigger: "unlock") }
            await settle("older check held") { centre.isHeld }
            access.value = readable ? newer : nil
            await dog.checkLocationAccess(newer, trigger: "authorization_change")
            centre.release()
            await held.value
        }
    }

    /// An allowed check that resumes after a denial keeps its alert and episode, each time access goes and comes
    /// back, whether or not the shell can read the authorisation again.
    @Test(arguments: [true, false])
    func anOlderAllowedCheckKeepsANewerDenialsAlert(readable: Bool) async {
        let rig = Rig()
        for round in 1...3 {
            await rig.overlap(.always, .denied, readable: readable)
            #expect(rig.alerts == 1)
            #expect(rig.adds == round)
            #expect(rig.dog.episode.isLocationEpisodeOpen())
            // The same denial again says nothing more.
            await rig.dog.checkLocationAccess(.denied, trigger: "unlock")
            #expect(rig.adds == round)
            rig.access.value = readable ? .always : nil
            await rig.dog.checkLocationAccess(.always, trigger: "foreground")
            #expect(rig.alerts == 0)
            #expect(!rig.dog.episode.isLocationEpisodeOpen())
        }
    }

    /// The other order: a denied check that resumes after access came back alerts no one.
    @Test(arguments: [true, false])
    func anOlderDeniedCheckDoesNotAlertOnceAccessIsBack(readable: Bool) async {
        let rig = Rig()
        for _ in 1...3 {
            await rig.overlap(.denied, .always, readable: readable)
            #expect(rig.adds == 0)
            #expect(!rig.dog.episode.isLocationEpisodeOpen())
        }
        rig.access.value = readable ? .denied : nil
        await rig.dog.checkLocationAccess(.denied, trigger: "unlock")
        #expect(rig.alerts == 1)
    }

    /// Access came back and its removal of the alert is still under way when Location is switched off again: the
    /// new alert waits for that removal, so it is not the one taken away.
    @Test func aLateRemovalDoesNotTakeANewerAlert() async {
        let rig = Rig()
        let (dog, centre) = (rig.dog, rig.centre)
        await dog.checkLocationAccess(.denied, trigger: "unlock")
        centre.hold(WatchdogIdentifiers.locationAlert)
        let restored = Task { await dog.checkLocationAccess(.always, trigger: "authorization_change") }
        await settle("removal held") { centre.isHeld }
        let denied = Task { await dog.checkLocationAccess(.denied, trigger: "authorization_change") }
        await settle("new episode open") { dog.episode.isLocationEpisodeOpen() }
        await drainTasks()
        centre.release()
        await restored.value
        await denied.value
        #expect(rig.alerts == 1)
        #expect(rig.adds == 2)
        #expect(dog.episode.isLocationEpisodeOpen())
    }

    /// Access comes back twice while the first removal is still under way: the second removal waits for the first,
    /// so the alert of the last denial, which waits for the second, outlives both.
    @Test func aSecondRemovalWaitsForTheFirst() async {
        let rig = Rig()
        let (dog, centre) = (rig.dog, rig.centre)
        await dog.checkLocationAccess(.denied, trigger: "unlock")
        centre.hold(WatchdogIdentifiers.locationAlert)
        var checks: [Task<Void, Never>] = []
        for authorization in [LocationAuthorization.always, .denied, .always, .denied] {
            let isOpen = authorization == .denied
            checks.append(Task { await dog.checkLocationAccess(authorization, trigger: "authorization_change") })
            await settle("episode follows \(authorization)") { dog.episode.isLocationEpisodeOpen() == isOpen }
            await drainTasks()
        }
        #expect(centre.isHeld)
        centre.release()
        for check in checks { await check.value }
        #expect(rig.alerts == 1)
        #expect(dog.episode.isLocationEpisodeOpen())
    }
}

/// A notification centre that holds the next removal of one identifier before it takes effect.
final class HeldRemovalCentre: WatchdogNotificationCentre {
    private struct Gate {
        var identifier: String?
        var waiter: CheckedContinuation<Void, Never>?
    }

    let base = FakeWatchdogCentre()
    private let gate = Mutex(Gate())

    var isHeld: Bool { gate.withLock { $0.waiter != nil } }
    func hold(_ identifier: String) { gate.withLock { $0.identifier = identifier } }

    func release() {
        let waiter = gate.withLock { gate in
            defer { gate.waiter = nil }
            return gate.waiter
        }
        waiter?.resume()
    }

    func schedule(_ notification: WatchdogNotification) async { await base.schedule(notification) }

    func remove(identifiers: [String]) async {
        let held = gate.withLock { gate in
            guard let identifier = gate.identifier, identifiers.contains(identifier) else { return false }
            gate.identifier = nil
            return true
        }
        if held {
            await withCheckedContinuation { continuation in gate.withLock { $0.waiter = continuation } }
        }
        await base.remove(identifiers: identifiers)
    }
}
