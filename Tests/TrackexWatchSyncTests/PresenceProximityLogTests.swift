import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// `presence_answer` logs the proof the policy is given, not the distance alone (round 4 low 1).
@Suite struct PresenceProximityLogTests {
    private let arrival = Date(timeIntervalSince1970: 1_781_604_000)

    private func fix(northMetres: Double, age: TimeInterval) -> PresenceAnswer.Fix {
        PresenceAnswer.Fix(
            latitude: 10 + northMetres / Contract.earthRadiusMetres * 180 / .pi, longitude: -30, horizontalAccuracy: 5,
            timestamp: arrival.addingTimeInterval(-age))
    }

    /// The fields as `WatchTracker.receivedAnswer` makes them: from the proof in the event it hands the policy.
    private func logged(_ answer: PresenceAnswer, watch: PresenceAnswer.Fix) -> [String: DiagnosticsValue]? {
        guard case let .presenceAnswer(_, _, proven) = answer.policyEvent(watch: watch, at: arrival) else { return nil }
        return PresenceAnswer.proximityFields(proven: proven)
    }

    @Test func aStalePhoneFixNearbyIsNotLoggedAsProven() {
        let watch = fix(northMetres: 0, age: 1)
        let answer = PresenceAnswer(pingID: UUID(), fix: fix(northMetres: 100, age: 60))
        #expect(!answer.provesNear(watch: watch, at: arrival))
        #expect(logged(answer, watch: watch) == ["proximity_proven": .bool(false)])
    }

    @Test func aCurrentPhoneFixNearbyIsLoggedAsProven() {
        let watch = fix(northMetres: 0, age: 1)
        let answer = PresenceAnswer(pingID: UUID(), fix: fix(northMetres: 100, age: 5))
        #expect(logged(answer, watch: watch) == ["proximity_proven": .bool(true)])
        #expect(logged(PresenceAnswer(pingID: UUID(), fix: nil), watch: watch) == ["proximity_proven": .bool(false)])
    }
}
