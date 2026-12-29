import Foundation
import Testing
import TrackexCore
import TrackexWatchSync
import WatchConnectivity
@testable import Trackex

/// The erase fence on the app link's delivery path, over a journal in a temporary folder.
@Suite struct WatchLinkAdmissionTests {
    private let reset = Date(timeIntervalSince1970: 1_781_600_000)
    private let erased = Date(timeIntervalSince1970: 1_781_600_100)

    private func makeLink(knowing old: UUID) throws -> WatchConnectivityLink {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("watch-admit-\(UUID().uuidString)")
        let journal = WatchEraseJournal(url: folder.appendingPathComponent("watch-erase.json"))
        journal.note(old)
        let request = WatchErase(requestedAt: reset)
        try journal.queue(request)
        try journal.acknowledge(WatchErase.Receipt(id: request.id, erasedAt: erased))
        let defaults = try #require(UserDefaults(suiteName: "watch-admit-\(UUID().uuidString)"))
        return WatchConnectivityLink(
            watchLogDirectory: folder, watchContexts: ReceivedWatchContextStore(defaults: defaults), eraseJournal: journal)
    }

    /// A batch envelope with a fix at each of `offsets` seconds from the reset.
    private func batch(_ install: UUID, offsets: [Double], sentAt: Date) throws -> [String: Any] {
        let points = offsets.map {
            Point(
                timestamp: reset.addingTimeInterval($0), utcOffsetMinutes: 0, latitude: 50, longitude: 10, altitude: nil,
                horizontalAccuracy: 5, speed: 0, course: 0, source: .watch)
        }
        let body = try WatchPayloadCodec.encode(WatchBatch(installID: install, seq: 1, points: points))
        return WatchErase.stamped(WatchPayloadCodec.envelope(body), at: sentAt)
    }

    private func held(_ link: WatchConnectivityLink, after info: [String: Any]) -> Int {
        link.session(WCSession.default, didReceiveUserInfo: info)
        return link.lock.withLock { link.early.count }
    }

    @Test func oldTrafficIsRefusedAndNewTrafficIsTaken() throws {
        let old = UUID()
        let link = try makeLink(knowing: old)
        let after = erased.addingTimeInterval(60)
        // Sent before the erase finished.
        #expect(held(link, after: try batch(UUID(), offsets: [200], sentAt: reset)) == 0)
        // An install the phone knew before the reset.
        #expect(held(link, after: try batch(old, offsets: [200], sentAt: after)) == 0)
        // One old fix in the middle of new ones.
        #expect(held(link, after: try batch(UUID(), offsets: [200, -3_600, 300], sentAt: after)) == 0)
        #expect(held(link, after: try batch(UUID(), offsets: [300, 200], sentAt: after)) == 1)
    }

    /// A body that does not decode names no install and no fix: the send time alone decides, and the receiver
    /// records the failure.
    @Test func aMalformedBatchIsJudgedByItsSendTime() throws {
        let link = try makeLink(knowing: UUID())
        let body = WatchPayloadCodec.envelope(Data("{}".utf8))
        #expect(held(link, after: WatchErase.stamped(body, at: reset)) == 0)
        #expect(held(link, after: WatchErase.stamped(body, at: erased.addingTimeInterval(60))) == 1)
    }
}
