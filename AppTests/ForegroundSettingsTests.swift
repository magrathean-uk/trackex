import Foundation
import Synchronization
import Testing
@testable import Trackex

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
}
