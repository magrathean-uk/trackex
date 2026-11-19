import Testing
@testable import TrackexWatchSync

/// The route a presence ping takes (`PresenceReach`).
@Suite struct PresenceReachTests {
    @Test func aPingIsAMessageOnlyWhileThePhoneIsReachable() {
        #expect(PresenceReach.route(activated: false, reachable: true) == nil)
        #expect(PresenceReach.route(activated: false, reachable: false) == nil)
        #expect(PresenceReach.route(activated: true, reachable: true) == .message)
        #expect(PresenceReach.route(activated: true, reachable: false) == .transfer)
    }
}
