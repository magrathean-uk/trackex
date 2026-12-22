import Foundation
import Testing
import TrackexWatchSync

@Suite struct ReArmEpisodeTests {
    @Test func deliveredAlertSurvivesMigrationAndAnotherRestart() throws {
        let legacy = Data(#"{"needsReArm":true,"notified":true}"#.utf8)
        var episode = try JSONDecoder().decode(ReArmEpisode.self, from: legacy)
        episode.begin()
        let id = try #require(episode.notificationID)
        #expect(!episode.owesNotification)
        episode = try JSONDecoder().decode(ReArmEpisode.self, from: JSONEncoder().encode(episode))
        episode.begin()
        #expect(episode.notificationID == id)
        #expect(!episode.owesNotification)
        episode.follow(.full)
        episode.begin()
        #expect(episode.notificationID != id)
        #expect(episode.owesNotification)
    }

    @Test func undeliveredAlertStaysDueUntilDeliveryOrStop() throws {
        var episode = ReArmEpisode()
        episode.begin()
        let id = try #require(episode.notificationID)
        episode.begin()
        #expect(episode.notificationID == id)
        #expect(episode.owesNotification)
        episode.markNotified()
        #expect(!episode.owesNotification)
        episode.follow(.idle)
        #expect(episode.notificationID == nil)
        #expect(!episode.owesNotification)
    }
}
