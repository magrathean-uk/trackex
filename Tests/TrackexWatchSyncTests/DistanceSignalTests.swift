import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// The distance trigger for a takeover: a fix more than 150 m from the anchor while the phone is absent.
@Suite struct DistanceSignalTests {
    private let start = Date(timeIntervalSince1970: 1_781_604_000)

    /// Positions along a line: the latitude stands for metres, so the limits are exact.
    private func position(_ metres: Double) -> Coordinate { Coordinate(latitude: metres, longitude: 0) }

    /// The signal of a fix at `metres`, `after` seconds from the last heartbeat (absent after 180).
    private func signal(anchor: Double?, fix metres: Double, accuracy: Double = 10, after seconds: TimeInterval = 200) -> DistanceSignal? {
        var policy = WatchTrackingPolicy(staleAfter: 180)
        _ = policy.handle(.heartbeat, at: start)
        _ = policy.handle(.arm, at: start)
        return policy.distanceSignal(
            anchor: anchor.map(position), fix: position(metres), accuracy: accuracy, at: start.addingTimeInterval(seconds),
            metres: { abs($0.latitude - $1.latitude) })
    }

    @Test func onlyAFixBeyondOneHundredAndFiftyMetresCounts() {
        #expect(signal(anchor: 0, fix: 150) == nil)
        #expect(signal(anchor: 0, fix: 151) == DistanceSignal(anchor: position(151), moving: true))
    }

    @Test func onlyAUsableAccuracyCounts() {
        #expect(signal(anchor: 0, fix: 200, accuracy: 65)?.moving == true)
        #expect(signal(anchor: 0, fix: 200, accuracy: 66) == nil)
        #expect(signal(anchor: 0, fix: 200, accuracy: -1) == nil)
    }

    @Test func aPresentPhoneGivesNoSignalAndKeepsTheAnchor() {
        #expect(signal(anchor: 0, fix: 200, after: 180) == nil)
    }

    @Test func theFirstFixSetsTheAnchorWithoutMoving() {
        #expect(signal(anchor: nil, fix: 40, accuracy: 100, after: 10) == DistanceSignal(anchor: position(40), moving: false))
    }

    /// Each signal moves the anchor, so a watch that then stays put stops counting as moving.
    @Test func eachSignalMovesTheAnchor() throws {
        let first = try #require(signal(anchor: 0, fix: 160))
        #expect(signal(anchor: first.anchor.latitude, fix: 170) == nil)
        #expect(signal(anchor: first.anchor.latitude, fix: 310) == nil)
        #expect(signal(anchor: first.anchor.latitude, fix: 311)?.anchor == position(311))
    }
}
