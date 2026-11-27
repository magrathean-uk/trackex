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

    @Test func aStalePhoneFixNearbyIsNotLoggedAsProven() {
        let watch = fix(northMetres: 0, age: 1)
        let answer = PresenceAnswer(pingID: UUID(), fix: fix(northMetres: 100, age: 60))
        #expect(!answer.provesNear(watch: watch, at: arrival))
        #expect(answer.proximityFields(watch: watch, at: arrival) == ["proximity_proven": .bool(false)])
    }

    @Test func aCurrentPhoneFixNearbyIsLoggedAsProven() {
        let watch = fix(northMetres: 0, age: 1)
        let answer = PresenceAnswer(pingID: UUID(), fix: fix(northMetres: 100, age: 5))
        #expect(answer.proximityFields(watch: watch, at: arrival) == ["proximity_proven": .bool(true)])
        #expect(PresenceAnswer(pingID: UUID(), fix: nil).proximityFields(watch: watch, at: arrival)
            == ["proximity_proven": .bool(false)])
    }
}
