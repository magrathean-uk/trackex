import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

private let t0 = Date(timeIntervalSince1970: 1_781_604_000)

private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

/// A synthetic place, nowhere in particular.
private let place = Coordinate(latitude: 10, longitude: 10)

/// A watch fix `north` metres north of `place`.
private func fix(north metres: Double, accuracy: Double) -> PresenceAnswer.Fix {
    let degrees = metres / Contract.earthRadiusMetres * 180 / .pi
    return PresenceAnswer.Fix(
        latitude: place.latitude + degrees, longitude: place.longitude, horizontalAccuracy: accuracy, timestamp: t0)
}

/// Mechanism A, armed with a heartbeat at t0, the heartbeat stale by 200 s, movement at `seconds`: the ping.
private func pinged(at seconds: TimeInterval = 200) throws -> (WatchTrackingPolicy, UUID) {
    var policy = WatchTrackingPolicy(mode: .a, staleAfter: 180)
    _ = policy.handle(.launched(bootID: "boot-1"), at: t0)
    _ = policy.handle(.heartbeat, at: t0)
    _ = policy.handle(.arm, at: t0)
    _ = policy.handle(.tick, at: at(seconds - 1))
    #expect(policy.handle(.moving, at: at(seconds)) == [.sendPresencePing])
    return (policy, try #require(policy.activePing).id)
}

/// The wait for the answer runs out at `seconds` with the watch still moving.
private func waitRunsOut(_ policy: inout WatchTrackingPolicy, at seconds: TimeInterval) {
    _ = policy.handle(.moving, at: at(seconds - 1))
    _ = policy.handle(.presenceTimeout, at: at(seconds))
}

/// The ping's route and what a delivered but unanswered ping counts for (`PresenceReach`).
@Suite struct PresenceReachTests {
    @Test func aPingIsAMessageOnlyWhileThePhoneIsReachable() {
        #expect(PresenceReach.route(activated: false, reachable: true) == nil)
        #expect(PresenceReach.route(activated: false, reachable: false) == nil)
        #expect(PresenceReach.route(activated: true, reachable: true) == .message)
        #expect(PresenceReach.route(activated: true, reachable: false) == .transfer)
    }

    @Test func nearThePhonePlaceNeedsAGoodFixWithinTheRadius() {
        #expect(PresenceReach.isNearPhonePlace(watch: fix(north: 20, accuracy: 15), phonePlace: place))
        // Distance plus accuracy is what counts.
        #expect(PresenceReach.isNearPhonePlace(watch: fix(north: 49, accuracy: 50), phonePlace: place))
        #expect(!PresenceReach.isNearPhonePlace(watch: fix(north: 51, accuracy: 50), phonePlace: place))
        #expect(!PresenceReach.isNearPhonePlace(watch: fix(north: 120, accuracy: 5), phonePlace: place))
    }

    @Test func noFixAPoorFixOrNoPlaceIsNeverNear() {
        #expect(!PresenceReach.isNearPhonePlace(watch: nil, phonePlace: place))
        #expect(!PresenceReach.isNearPhonePlace(watch: fix(north: 0, accuracy: 10), phonePlace: nil))
        #expect(!PresenceReach.isNearPhonePlace(watch: fix(north: 0, accuracy: 80), phonePlace: place))
        #expect(!PresenceReach.isNearPhonePlace(watch: fix(north: 0, accuracy: -1), phonePlace: place))
    }

    /// The 19 Nov 12:49 case: the ping reached the suspended phone at home, its app never ran to answer, and the
    /// watch was where the phone was last heard. The watch stays dormant and the phone counts as present.
    @Test func aPingDeliveredNearThePhonePlaceKeepsTheWatchDormant() throws {
        var (policy, id) = try pinged()
        _ = policy.handle(.presenceDelivered(pingID: id, nearPhonePlace: true), at: at(200.4))
        #expect(policy.deliveredNearPingID == id)
        waitRunsOut(&policy, at: 200 + WatchTrackingPolicy.presenceWait)
        #expect(policy.state == .dormant)
        #expect(!policy.isTakeoverPending)
        #expect(!policy.phoneAbsent)
        #expect(policy.answeredNearAt == at(200 + WatchTrackingPolicy.presenceWait))
        #expect(policy.elsewhereSince == nil)
    }

    /// A phone left at home: the first ping reached it while the watch was still at home, the next one only once
    /// the watch was away from that place, so the watch takes over then.
    @Test func aPhoneLeftAtHomeStillLeadsToATakeover() throws {
        var (policy, first) = try pinged()
        _ = policy.handle(.presenceDelivered(pingID: first, nearPhonePlace: true), at: at(200.4))
        waitRunsOut(&policy, at: 230)
        #expect(policy.state == .dormant)
        // The near verdict lasts `nearAnswerValidity`; the next movement after it asks again.
        #expect(policy.handle(.moving, at: at(291)) == [.sendPresencePing])
        let second = try #require(policy.activePing).id
        _ = policy.handle(.presenceDelivered(pingID: second, nearPhonePlace: false), at: at(291.5))
        #expect(policy.deliveredNearPingID == nil)
        waitRunsOut(&policy, at: 321)
        #expect(policy.state == .full)
        #expect(policy.elsewhereSince == at(321))
    }

    @Test func aPingNeverDeliveredStillTakesOver() throws {
        var (policy, _) = try pinged()
        waitRunsOut(&policy, at: 230)
        #expect(policy.state == .full)
    }

    @Test func aFarAnswerWithinTheWaitBeatsADeliveryNearThePlace() throws {
        var (policy, id) = try pinged()
        _ = policy.handle(.presenceDelivered(pingID: id, nearPhonePlace: true), at: at(200.4))
        _ = policy.handle(.presenceAnswer(pingID: id, verdict: .far), at: at(205))
        #expect(policy.state == .full)
        #expect(policy.deliveredNearPingID == nil)
    }

    @Test func aDeliveryOfAnOlderPingOrAfterTheTakeoverChangesNothing() throws {
        var (policy, _) = try pinged()
        _ = policy.handle(.presenceDelivered(pingID: UUID(), nearPhonePlace: true), at: at(201))
        #expect(policy.deliveredNearPingID == nil)
        waitRunsOut(&policy, at: 230)
        #expect(policy.state == .full)

        var (late, id) = try pinged()
        waitRunsOut(&late, at: 230)
        _ = late.handle(.presenceDelivered(pingID: id, nearPhonePlace: true), at: at(240))
        #expect(late.state == .full)
        #expect(late.deliveredNearPingID == nil)
    }

    /// A state file written by a build without the delivery mark still loads.
    @Test func aStateWithoutTheDeliveryMarkDecodes() throws {
        let (policy, _) = try pinged()
        let data = try JSONEncoder().encode(policy)
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "deliveredNearPingID")
        let old = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(WatchTrackingPolicy.self, from: old)
        #expect(decoded.deliveredNearPingID == nil)
        #expect(decoded.activePing == policy.activePing)
    }
}
