import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

private let t0 = Date(timeIntervalSince1970: 1_781_604_000)

private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

/// A policy under mechanism A, armed, with a heartbeat at t0 and the first launch recorded.
private func armedA(staleAfter: TimeInterval = 180) -> WatchTrackingPolicy {
    var policy = WatchTrackingPolicy(staleAfter: staleAfter)
    _ = policy.handle(.launched(bootID: "boot-1"), at: t0)
    _ = policy.handle(.heartbeat, at: t0)
    _ = policy.handle(.arm, at: t0)
    return policy
}

/// A: movement with the phone absent, then the presence ping's wait running out without an answer.
private func takeOver(_ policy: inout WatchTrackingPolicy, at seconds: TimeInterval) {
    _ = policy.handle(.moving, at: at(seconds))
    _ = policy.handle(.presenceTimeout, at: at(seconds + WatchTrackingPolicy.presenceWait))
}

/// The limits: the age at which a heartbeat goes stale, and how little movement keeps full tracking.
extension WatchTrackingPolicyTests {
    /// A heartbeat is still fresh at exactly the configured age and stale one second later. Each side of the
    /// boundary has its own policy, so a ping or wait on one cannot affect the other.
    @Test(arguments: [60.0, 300, 600] as [TimeInterval])
    func aConfiguredHeartbeatGoesStaleJustAfterItsExactAge(staleAfter: TimeInterval) {
        var present = armedA()
        _ = present.handle(.configure(staleAfter: staleAfter), at: at(30))
        #expect(present.handle(.moving, at: at(staleAfter)) == [])
        #expect(!present.phoneAbsent && !present.isPhoneAbsent(at: at(staleAfter)))
        #expect(!present.isTakeoverPending)

        var absent = armedA()
        _ = absent.handle(.configure(staleAfter: staleAfter), at: at(30))
        #expect(absent.handle(.moving, at: at(staleAfter + 1)) == [.sendPresencePing])
        #expect(absent.phoneAbsent && absent.isTakeoverPending)
        #expect(absent.state == .dormant)
    }

    /// Review of round 1: full tracking at 0.2 m/s, an accurate fix a second, run through the watch's spacing as
    /// `WatchTracker` does (only a spaced point is `keptPoint`). The held points every 50 s must not starve the
    /// movement evidence: at 600 s the wearer is still walking and tracking must go on.
    @Test func aSlowWalkWithHeldPointsKeepsFullTracking() {
        var policy = armedA()
        takeOver(&policy, at: 200)
        #expect(policy.state == .full)
        let metresPerDegree = Contract.earthRadiusMetres * Double.pi / 180
        var spacing = PointSpacing()
        for second in 0...900 {
            let now = at(230 + Double(second))
            let fix = Point(timestamp: now, utcOffsetMinutes: 0, latitude: 50 + 0.2 * Double(second) / metresPerDegree,
                            longitude: 10, altitude: nil, horizontalAccuracy: 3, speed: 0.2, course: 0, source: .watch)
            if spacing.keep(fix, holdAfter: PointSpacing.watchHoldSeconds) == .spaced { _ = policy.handle(.keptPoint, at: now) }
            _ = policy.handle(.tick, at: now)
            #expect(policy.state == .full, "tracking ended at \(second) s")
            if policy.state != .full { break }
        }
    }
}
