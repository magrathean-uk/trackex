import Foundation
import Synchronization
import Testing
@testable import Trackex

private final class CountingNotifications: Sendable {
    private let state = Mutex((reads: 0, asks: 0, answer: PermissionAnswer.notAsked))

    var reads: Int { state.withLock { $0.reads } }
    var asks: Int { state.withLock { $0.asks } }
    func set(_ answer: PermissionAnswer) { state.withLock { $0.answer = answer } }

    var permission: NotificationPermission {
        NotificationPermission(
            read: { self.state.withLock { $0.reads += 1; return $0.answer } },
            ask: { self.state.withLock { $0.asks += 1; $0.answer = .granted } })
    }
}

@MainActor private final class Reads {
    var stops = 0
    var notifications = 0

    func run(_ events: PermissionRefresh...) async {
        for event in events {
            await event.run(checkStop: { self.stops += 1 }, readNotifications: { self.notifications += 1 })
        }
    }
}

@Suite @MainActor struct ForegroundSettingsTests {
    /// Cold entry: the tabs check the stop, and Settings reconciles once as it is entered.
    @Test func coldEntryReconcilesSettings() async {
        let reads = Reads()
        await reads.run(.tabsShown, .settingsEntered)
        #expect(reads.stops == 2 && reads.notifications == 1)
    }

    /// The tabs run the one checked stop, which is what opens a stop for a silent alert; the notification read
    /// of an activation is `AppModel.sceneBecameActive`'s, so Settings adds none.
    @Test func eachActivationWithSettingsVisibleHasOneOwner() async {
        let reads = Reads()
        for activation in 1...3 {
            await reads.run(.tabsActivated, .settingsActivated)
            #expect(reads.stops == activation && reads.notifications == 0)
        }
    }

    /// Both callers request, then publish with `notificationAnswer()`.
    @Test func theAnswerARequestReadIsNotReadAgain() async {
        let centre = CountingNotifications()
        let requester = PermissionRequester(notifications: centre.permission)
        #expect(await requester.requestNotifications() == .granted)
        #expect(await requester.notificationAnswer() == .granted)
        #expect(centre.asks == 1 && centre.reads == 1)

        // Back from the system settings.
        centre.set(.refused)
        #expect(await requester.notificationAnswer() == .refused)
        #expect(centre.reads == 2)
    }
}
