import Foundation
import Testing
@testable import TrackexWatchSync

/// The pending "Check Trackex recording" notification and the stillness rule after a launch that finds a recording.
@Suite struct RecordingCheckTests {
    private let t0 = Date(timeIntervalSince1970: 1_781_604_000)
    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    @Test func aLaunchThatFindsARecordingLeavesTheCheckUntilAFixArrives() {
        var check = RecordingCheck()
        check.launched(recording: true)
        for tick in [0.0, 15, 900] {
            #expect(check.step(recording: true, opened: false, at: at(tick)) == .leave)
        }
        // The state may leave the recording without a fix, for example when the phone is heard again.
        #expect(check.step(recording: false, opened: false, at: at(915)) == .leave)
        #expect(check.mayBeInterrupted(recording: false, opened: false))

        var resumed = check
        resumed.recorded(at: at(930))
        #expect(!resumed.mayBeInterrupted(recording: true, opened: false))
        #expect(resumed.step(recording: true, opened: false, at: at(930)) == .schedule)

        #expect(check.step(recording: false, opened: true, at: at(930)) == .withdraw, "the owner has opened the app")
    }

    @Test func onlyANewFixMovesTheCheckForward() {
        var check = RecordingCheck()
        check.launched(recording: false)
        #expect(check.step(recording: false, opened: true, at: at(0)) == .withdraw)
        #expect(check.step(recording: false, opened: true, at: at(15)) == .leave)
        check.recorded(at: at(20))
        #expect(check.step(recording: true, opened: true, at: at(20)) == .schedule)
        let later = 20 + RecordingCheck.refresh
        #expect(check.step(recording: true, opened: true, at: at(later)) == .leave, "a tick is no sign of a recording")
        check.recorded(at: at(30))
        #expect(check.step(recording: true, opened: true, at: at(35)) == .leave)
        #expect(check.step(recording: true, opened: true, at: at(later)) == .schedule)
        #expect(check.step(recording: false, opened: true, at: at(later + 1)) == .withdraw)
    }

    /// Movement at 220 s, then the app is gone. A launch two hours later finds the recording.
    @Test func stillnessIsJudgedAgainOnlyFromTheFirstFixAfterALaunch() {
        var policy = WatchTrackingPolicy(staleAfter: 180)
        _ = policy.handle(.launched(bootID: "boot-1"), at: t0)
        _ = policy.handle(.heartbeat, at: t0)
        _ = policy.handle(.arm, at: t0)
        _ = policy.handle(.moving, at: at(190))
        _ = policy.handle(.presenceTimeout, at: at(220))
        #expect(policy.state == .full)

        #expect(policy.handle(.launched(bootID: "boot-1"), at: at(7_200)) == [])
        #expect(policy.handle(.tick, at: at(7_215)) == [])
        #expect(policy.handle(.tick, at: at(9_000)) == [])
        #expect(policy.state == .full, "nothing shows that the recording ended by itself")

        #expect(policy.handle(.firstFix, at: at(9_010)) == [])
        #expect(policy.awaitsFix == nil)
        _ = policy.handle(.tick, at: at(9_010 + WatchTrackingPolicy.stillAfter - 1))
        #expect(policy.state == .full)
        #expect(policy.handle(.tick, at: at(9_010 + WatchTrackingPolicy.stillAfter)) == [.flush])
        #expect(policy.state == .dormant)
    }

    /// The phone coming back ends such a recording as it ends any other.
    @Test func aHeartbeatEndsARecordingFoundAtLaunch() {
        var policy = WatchTrackingPolicy(staleAfter: 180)
        _ = policy.handle(.launched(bootID: "boot-1"), at: t0)
        _ = policy.handle(.heartbeat, at: t0)
        _ = policy.handle(.arm, at: t0)
        _ = policy.handle(.moving, at: at(190))
        _ = policy.handle(.presenceTimeout, at: at(220))
        _ = policy.handle(.launched(bootID: "boot-1"), at: at(7_200))
        #expect(policy.handle(.heartbeat, at: at(7_300)) == [.flush])
        #expect(policy.state == .dormant)
        #expect(policy.awaitsFix == nil)

        // The next takeover was not found at launch: without a single fix it ends by the stillness rule.
        _ = policy.handle(.moving, at: at(7_490))
        _ = policy.handle(.presenceTimeout, at: at(7_520))
        #expect(policy.state == .full)
        #expect(policy.handle(.tick, at: at(7_490 + WatchTrackingPolicy.stillAfter - 1)) == [])
        #expect(policy.handle(.tick, at: at(7_490 + WatchTrackingPolicy.stillAfter)) == [.flush])
        #expect(policy.state == .dormant)
    }
}
