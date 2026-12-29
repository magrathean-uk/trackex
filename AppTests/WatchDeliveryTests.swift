import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexWatchSync
import WatchConnectivity
@testable import Trackex

/// The app link decodes each Watch delivery once (#75). The dictionaries carry bodies that are not payloads,
/// while the link's decoder answers with a synthetic one: anything that reads the dictionary again sees nothing.
@Suite struct WatchLinkDeliveryTests {
    private final class Decodes: Sendable {
        private let value = Mutex(0)
        var count: Int { value.withLock { $0 } }
        func add() { value.withLock { $0 += 1 } }
    }

    private func makeLink(
        answering body: Data, decodes: Decodes, store: ReceivedWatchContextStore
    ) -> WatchConnectivityLink {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("watch-link-\(UUID().uuidString)")
        return WatchConnectivityLink(
            watchLogDirectory: folder, watchContexts: store,
            eraseJournal: WatchEraseJournal(url: folder.appendingPathComponent("watch-erase.json")),
            decode: { inbound in
                decodes.add()
                switch inbound {
                case .batch: return WatchDelivery(.batch(body))
                case .watchContext: return WatchDelivery(.watchContext(body))
                case .storedWatchContext: return WatchDelivery(.storedWatchContext(body))
                case .presencePing: return WatchDelivery(inbound)
                }
            })
    }

    private func makeStore() throws -> ReceivedWatchContextStore {
        ReceivedWatchContextStore(defaults: try #require(UserDefaults(suiteName: "watch-link-\(UUID().uuidString)")))
    }

    private let unreadable = WatchPayloadCodec.envelope(Data("{}".utf8))

    @Test func aBatchIsDecodedOnceForAdmissionLastHeardAndTheReceiver() throws {
        let store = try makeStore()
        let heard = Date(timeIntervalSince1970: 1_781_600_000)
        let context = WatchContext(installID: UUID(), state: .full, lastSeq: 1)
        store.save(ReceivedWatchContext(context, receivedAt: heard, reportedAt: heard))
        let times = [20.0, 40, 10].map { heard.addingTimeInterval(3_600 + $0) }
        let points = times.map {
            Point(
                timestamp: $0, utcOffsetMinutes: 0, latitude: 50, longitude: 10, altitude: nil, horizontalAccuracy: 5,
                speed: 0, course: 0, source: .watch)
        }
        let body = try WatchPayloadCodec.encode(WatchBatch(installID: context.installID, seq: 1, points: points))
        let decodes = Decodes()
        let link = makeLink(answering: body, decodes: decodes, store: store)

        link.session(WCSession.default, didReceiveUserInfo: unreadable)

        #expect(decodes.count == 1)
        #expect(store.load()?.heardAt == times[1])
        let held = link.lock.withLock { link.early }
        #expect(held.count == 1)
        #expect(held.first?.installID == context.installID)
        #expect(held.first?.oldestFix == times[2])
    }

    @Test func aContextIsDecodedOnceAndKeepsItsWaitingPoints() throws {
        let store = try makeStore()
        let context = WatchContext(installID: UUID(), state: .dormant, lastSeq: 4, ackedSeq: 3)
        let decodes = Decodes()
        let link = makeLink(answering: try WatchPayloadCodec.encode(context), decodes: decodes, store: store)
        var info = unreadable
        info[WatchContext.waitingPointsKey] = 7

        link.session(WCSession.default, didReceiveApplicationContext: info)

        #expect(decodes.count == 1)
        #expect(store.load()?.lastSeq == 4)
        #expect(store.load()?.waitingPoints == 7)
        #expect(link.lock.withLock { link.early.count } == 1)
    }

    @Test func aReplayedContextIsDecodedOnceAndNeedsAFloor() throws {
        let floor = WatchContext(installID: UUID(), state: .dormant, lastSeq: 4, ackedSeq: 3)
        let none = WatchContext(installID: UUID(), state: .dormant, lastSeq: 4)
        for (context, held) in [(floor, 1), (none, 0)] {
            let store = try makeStore()
            let decodes = Decodes()
            let link = makeLink(answering: try WatchPayloadCodec.encode(context), decodes: decodes, store: store)

            link.replayReceivedContext(unreadable)

            #expect(decodes.count == 1)
            #expect(link.lock.withLock { link.early.count } == held)
            #expect((store.load() != nil) == (held == 1))
        }
    }
}
