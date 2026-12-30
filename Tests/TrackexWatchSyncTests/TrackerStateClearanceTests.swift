import Foundation
import Testing
import TrackexCore
import TrackexWatchSync

/// The watch tracker's state file holds no position the zones withhold (#164). Synthetic points only.
@Suite struct TrackerStateClearanceTests {
    private let zone = ZoneCircle(centre: watchPoint(50).coordinate, radiusMetres: 20)
    /// About 4.5 m outside the rim.
    private let position = watchPoint(28)

    private func reloaded(accuracy: Double?, zones: [ZoneCircle]) throws -> MotionAnchor? {
        var snapshot = TrackerSnapshot()
        snapshot.phoneZones = zones
        snapshot.motionAnchor = MotionAnchor(
            latitude: position.latitude, longitude: position.longitude, accuracy: accuracy)
        return try JSONDecoder().decode(TrackerSnapshot.self, from: JSONEncoder().encode(snapshot)).motionAnchor
    }

    @Test func theMotionAnchorIsWrittenOnlyWhenItsAccuracyClearsTheZones() throws {
        #expect(try reloaded(accuracy: 6, zones: [zone]) == nil)
        #expect(try reloaded(accuracy: nil, zones: [zone]) == nil)
        #expect(try reloaded(accuracy: -1, zones: [zone]) == nil)
        #expect(try reloaded(accuracy: 1, zones: [zone])?.accuracy == 1)
        #expect(try reloaded(accuracy: nil, zones: []) != nil)
    }
}
