import Foundation
import Testing
import TrackexCore
@testable import TrackexHistory

/// The deadline fallback names its cause by whether the hub was reached, not only by the clock.
@Suite struct HistoryReachTests {
    @Test func aSilentNetworkPastTheDeadlineIsOfflineNotSlow() async throws {
        let rig = try Rig(cacheDeadline: .milliseconds(50))
        await rig.hub.setDays([.init(nil, [summary(day1)], nil, "d-1")])
        let first = try await rig.history.days(from: day1, to: day10)
        // Nothing connects and nothing fails: the deadline wins, but the hub was never reached.
        await rig.hub.goSilent()
        await rig.hub.stall()
        let silent = try await rig.history.days(from: day1, to: day10)
        #expect(silent.origin == .cache)
        #expect(silent.value == first.value)
        #expect(silent.cacheCause == .unreachable)
        #expect(await rig.history.lastCacheCause == .unreachable)
    }

    @Test func anUploadThatReachedTheHubDoesNotMakeAnUnreachedReadSlow() async throws {
        let rig = try Rig(cacheDeadline: .milliseconds(400))
        await rig.hub.setDays([.init(nil, [summary(day1)], nil, "d-1")])
        _ = try await rig.history.days(from: day1, to: day10)
        await rig.hub.goSilent()
        await rig.hub.stall()
        // While the read waits, another request verifies TLS: the read's own connection never did.
        let reading = Task { try await rig.history.days(from: day1, to: day10) }
        await rig.hub.waitUntilStalled()
        await rig.hub.contactElsewhere()
        let read = try await reading.value
        #expect(await rig.hub.contactsDuringRead == 1)
        #expect(read.origin == .cache)
        #expect(read.cacheCause == .unreachable)
        #expect(await rig.history.lastCacheCause == .unreachable)
    }
}
