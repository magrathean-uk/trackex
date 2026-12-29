import Foundation
import Testing
import TrackexCore
@testable import Trackex

@Suite @MainActor struct WatchdogTrackingStateTests {
    private func point(at seconds: TimeInterval) -> Point {
        Point(
            timestamp: Date(timeIntervalSince1970: seconds), utcOffsetMinutes: 0, latitude: 1, longitude: 2, altitude: nil,
            horizontalAccuracy: 10, speed: -1, course: -1, source: .phone)
    }

    /// The watchdog's recency: the newest recorded time, whatever order the points arrive in, also after a relaunch.
    @Test func keepsTheNewestRecordedTimeAcrossARelaunch() {
        let defaults = freshDefaults()
        let state = WatchdogTrackingState(defaults: defaults)
        #expect(state.lastRecordedAt == nil)
        state.didRecord(point(at: 2000))
        state.didRecord(point(at: 1000))
        #expect(state.lastRecordedAt == Date(timeIntervalSince1970: 2000))

        let relaunched = WatchdogTrackingState(defaults: defaults)
        #expect(relaunched.lastRecordedAt == Date(timeIntervalSince1970: 2000))
        relaunched.didRecord(point(at: 1500))
        #expect(relaunched.lastRecordedAt == Date(timeIntervalSince1970: 2000))
        relaunched.didRecord(point(at: 3000))
        #expect(relaunched.lastRecordedAt == Date(timeIntervalSince1970: 3000))
    }

    /// What a presence answer carries: the newest fix this process has seen. Recording a point does not set it, and a
    /// relaunch starts without one.
    @Test func keepsTheNewestSeenFixInMemoryOnly() {
        let defaults = freshDefaults()
        let state = WatchdogTrackingState(defaults: defaults)
        state.didRecord(point(at: 5000))
        #expect(state.lastFix == nil)
        state.noteFix(point(at: 2000))
        state.noteFix(point(at: 1000))
        #expect(state.lastFix == point(at: 2000))
        state.noteFix(point(at: 3000))
        #expect(state.lastFix == point(at: 3000))
        #expect(state.lastRecordedAt == Date(timeIntervalSince1970: 5000), "a seen fix is not a recorded one")

        #expect(WatchdogTrackingState(defaults: defaults).lastFix == nil)
    }
}
