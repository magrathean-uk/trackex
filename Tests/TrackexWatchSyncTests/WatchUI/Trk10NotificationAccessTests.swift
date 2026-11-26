import Testing
import TrackexWatchSync

@Test func anArmedWatchWarnsWhenAlertsAreUnsupported() {
    let access = NotificationAccess(authorization: "authorized", alert: "notSupported")
    let armed: WatchState = .dormant
    #expect(NotificationAccess.warns(state: armed, access: access))
    #expect(!NotificationAccess.warns(state: .stopped, access: access))
}
