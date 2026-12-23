import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// "Last heard from watch" on the phone (B1W review): dated by what the watch sent, never by when it arrived.
@Suite struct WatchHeardTests {
    /// Tracking, last heard on day one; the next morning is 13 hours and 39 minutes later.
    private let heard = Date(timeIntervalSince1970: 1_781_604_000 + 3_600)
    private var morning: Date { heard.addingTimeInterval(13 * 3_600 + 39 * 60) }

    private func trackingStore() throws -> ReceivedWatchContextStore {
        let defaults = try #require(UserDefaults(suiteName: "watch-heard-tests-\(UUID().uuidString)"))
        let store = ReceivedWatchContextStore(defaults: defaults)
        let context = WatchContext(installID: UUID(), state: .full, lastSeq: 3)
        store.save(ReceivedWatchContext(context, receivedAt: heard, reportedAt: heard))
        return store
    }

    /// A day-old ping queued on the watch and a duplicate batch delivered the next morning say nothing new:
    /// "last heard" stays at the evening, so the silent watch is still flagged. A fresh ping does move it.
    @Test func aQueuedPingOrADuplicateBatchDoesNotCountAsHeardNow() throws {
        let store = try trackingStore()
        let oldPing = PresencePing(sentAt: heard.addingTimeInterval(-10 * 3_600))
        store.noteInbound(oldPing.userInfo, now: morning)
        let points = watchTrack(0..<5)
        let duplicate = WatchBatch(installID: UUID(), seq: 2, points: points)
        store.noteInbound(WatchPayloadCodec.envelope(try WatchPayloadCodec.encode(duplicate)), now: morning)
        store.noteInbound(["other": 1], now: morning)
        let loaded = try #require(store.load())
        #expect(loaded.heardAt == heard)
        #expect(WatchPhoneStatus(loaded, ackedSeq: 3).stateText(now: morning) == "Tracking, last known")

        let fresh = PresencePing(sentAt: morning.addingTimeInterval(-120))
        store.noteInbound(fresh.userInfo, now: morning)
        #expect(store.load()?.heardAt == fresh.sentAt)
        // A send time ahead of the phone's clock counts as the phone's now.
        let ahead = PresencePing(sentAt: morning.addingTimeInterval(3_600))
        store.noteInbound(ahead.userInfo, now: morning.addingTimeInterval(600))
        #expect(store.load()?.heardAt == morning.addingTimeInterval(600))
    }

    /// What the watch really sends carries its send stamp: a new batch counts as heard at its newest point, and a
    /// ping at its own time.
    @Test func aNewBatchAndAPingAsTheWatchSendsThemCountAsHeard() throws {
        let store = try trackingStore()
        let points = watchTrack(5_000..<5_005)
        let batch = WatchBatch(installID: UUID(), seq: 4, points: points)
        store.noteInbound(WatchErase.stamped(WatchPayloadCodec.envelope(try WatchPayloadCodec.encode(batch))), now: morning)
        #expect(store.load()?.heardAt == points.last?.timestamp)

        let ping = PresencePing(sentAt: morning.addingTimeInterval(-120))
        store.noteInbound(WatchErase.stamped(ping.userInfo), now: morning)
        #expect(store.load()?.heardAt == ping.sentAt)
    }

    /// A Tracking context queued 13 hours ago (the watch powered off since) arrives the next morning: it has no
    /// send time, so it updates the state but is not saved as fresh word from the watch.
    @Test func aContextOfUnknownAgeIsNotSavedAsFresh() throws {
        let store = try trackingStore()
        let queued = WatchContext(installID: UUID(), state: .full, lastSeq: 4)
        store.save(ReceivedWatchContext(queued, receivedAt: morning, reportedAt: nil))
        let loaded = try #require(store.load())
        #expect(loaded.lastSeq == 4 && loaded.heardAt == heard)
        let status = WatchPhoneStatus(loaded, ackedSeq: 4)
        #expect(status.isStale(now: morning) && status.stateText(now: morning) == "Tracking, last known")

        // With nothing dated ever, the age is unknown: flagged, never taken as now.
        let defaults = try #require(UserDefaults(suiteName: "watch-heard-tests-\(UUID().uuidString)"))
        let first = ReceivedWatchContextStore(defaults: defaults)
        first.save(ReceivedWatchContext(queued, receivedAt: morning, reportedAt: nil))
        let unheard = WatchPhoneStatus(try #require(first.load()), ackedSeq: 4)
        #expect(unheard.lastHeard == nil && unheard.heardText(now: morning) == "Unknown")
        #expect(unheard.isStale(now: morning) && unheard.staleLine(now: morning) == WatchPhoneStatus.unheardLine)
    }

    /// Build 13 saved only `receivedAt` (17:21). The phone clock is set back and a report stamped 17:00 arrives:
    /// the old receipt time is kept as a lower bound, so "last heard" does not move backwards.
    @Test func buildThirteensReceiptTimeIsALowerBoundForLastHeard() throws {
        let defaults = try #require(UserDefaults(suiteName: "watch-heard-tests-\(UUID().uuidString)"))
        let id = UUID()
        let old = #"{"installID":"\#(id.uuidString)","state":"full","lastSeq":4,"#
            + #""receivedAt":\#(heard.timeIntervalSinceReferenceDate)}"#
        defaults.set(Data(old.utf8), forKey: ReceivedWatchContextStore.key)
        let store = ReceivedWatchContextStore(defaults: defaults)
        let earlier = heard.addingTimeInterval(-21 * 60)
        store.save(ReceivedWatchContext(
            WatchContext(installID: id, state: .full, lastSeq: 5), receivedAt: earlier, reportedAt: earlier))
        let loaded = try #require(store.load())
        #expect(loaded.lastSeq == 5 && loaded.heardAt == heard)
    }

    /// A reload that read Tracking and was suspended finishes after a later reload that read Stopped: only the
    /// later one is shown, so neither the state nor its time goes back.
    @MainActor @Test func aLateReloadDoesNotOverwriteANewerOne() async {
        let reloads = LatestReload()
        let shown = Shown()
        let (started, startedSignal) = AsyncStream.makeStream(of: Void.self)
        let (release, releaseSignal) = AsyncStream.makeStream(of: Void.self)
        let first = Task { @MainActor in
            await reloads.run({ () async -> String in
                startedSignal.yield()
                for await _ in release { break }
                return "Tracking"
            }, publish: { shown.values.append($0) })
        }
        for await _ in started { break }
        await reloads.run({ "Stopped" }, publish: { shown.values.append($0) })
        releaseSignal.yield()
        await first.value
        #expect(shown.values == ["Stopped"])
    }
}

@MainActor private final class Shown {
    var values: [String] = []
}
