import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

@Suite struct WatchSyncThrottleTests {
    private let id = UUID()
    private let start = Date(timeIntervalSince1970: 1_781_605_200)

    private func batch(_ seq: Int) -> WatchBatch { WatchBatch(installID: id, seq: seq, points: [watchPoint(seq)]) }

    @Test func thePhoneIsBehindOnlyBelowAFloorAboveZero() {
        #expect(!WatchSyncThrottle.phoneIsBehind(nil, installID: id, floor: 0))
        #expect(WatchSyncThrottle.phoneIsBehind(nil, installID: id, floor: 3))
        #expect(WatchSyncThrottle.phoneIsBehind(WatchAck(installID: UUID(), ackedSeq: 9), installID: id, floor: 3))
        #expect(WatchSyncThrottle.phoneIsBehind(WatchAck(installID: id, ackedSeq: 2), installID: id, floor: 3))
        #expect(!WatchSyncThrottle.phoneIsBehind(WatchAck(installID: id, ackedSeq: 3), installID: id, floor: 3))
    }

    @Test func anUnchangedContextIsRepublishedAtMostOnceAMinuteWhileThePhoneIsBehind() {
        var throttle = WatchSyncThrottle()
        let context = WatchContext(installID: id, state: .full, lastSeq: 6, ackedSeq: 3)
        #expect(throttle.shouldPublish(context, phoneAck: nil, now: start))
        throttle.notePublished(context, now: start)
        #expect(!throttle.shouldPublish(context, phoneAck: nil, now: start.addingTimeInterval(1)))
        #expect(!throttle.shouldPublish(context, phoneAck: WatchAck(installID: id, ackedSeq: 2), now: start.addingTimeInterval(59)))
        #expect(throttle.shouldPublish(context, phoneAck: nil, now: start.addingTimeInterval(60)))
        throttle.notePublished(context, now: start.addingTimeInterval(60))
        #expect(!throttle.shouldPublish(context, phoneAck: nil, now: start.addingTimeInterval(61)))
        // Caught up: an unchanged context is not sent again.
        #expect(!throttle.shouldPublish(context, phoneAck: WatchAck(installID: id, ackedSeq: 3), now: start.addingTimeInterval(500)))
        // A changed context always goes out.
        let next = WatchContext(installID: id, state: .full, lastSeq: 7, ackedSeq: 3)
        #expect(throttle.shouldPublish(next, phoneAck: WatchAck(installID: id, ackedSeq: 3), now: start.addingTimeInterval(501)))
    }

    @Test func aContextResendsEachBatchAtMostOnceAMinuteUnlessItsAckDeletedOne() {
        var throttle = WatchSyncThrottle()
        let batches = [batch(4), batch(5)]
        #expect(throttle.resendable(batches, ackDeleted: false, now: start).map(\.seq) == [4, 5])
        throttle.noteSent([4, 5], unacknowledged: [4, 5], now: start)
        #expect(throttle.resendable(batches, ackDeleted: false, now: start.addingTimeInterval(59)).isEmpty)
        #expect(throttle.resendable(batches, ackDeleted: true, now: start.addingTimeInterval(59)).map(\.seq) == [4, 5])
        #expect(throttle.resendable(batches, ackDeleted: false, now: start.addingTimeInterval(60)).map(\.seq) == [4, 5])
        // A newly sealed batch was never sent, so it goes at once.
        #expect(throttle.resendable(batches + [batch(6)], ackDeleted: false, now: start.addingTimeInterval(1)).map(\.seq) == [6])
        // Acknowledged batches are forgotten; a later sequence starts unthrottled.
        throttle.noteSent([], unacknowledged: [5], now: start.addingTimeInterval(2))
        #expect(throttle.resendable([batch(4)], ackDeleted: false, now: start.addingTimeInterval(3)).map(\.seq) == [4])
    }

    /// A walk with the phone app not running: every flush seals one batch, and each earlier one was delivered but not
    /// acknowledged. A flush sends only the new batch; the phone's next context sends the others again.
    @Test func aFlushSendsOnlyTheBatchesNotSentYet() {
        var throttle = WatchSyncThrottle()
        var transfers: [Int] = []
        for seq in 1...5 {
            let now = start.addingTimeInterval(Double(seq) * 500)
            let sent = throttle.unsent((1...seq).map(batch)).map(\.seq)
            transfers += sent
            throttle.noteSent(sent, unacknowledged: Array(1...seq), now: now)
        }
        #expect(transfers == [1, 2, 3, 4, 5])
        // Batch 6 was sealed but WatchConnectivity did not take it: it is still due.
        #expect(throttle.unsent((1...6).map(batch)).map(\.seq) == [6])
        let heard = start.addingTimeInterval(5 * 500 + 60)
        #expect(throttle.resendable((1...5).map(batch), ackDeleted: false, now: heard).map(\.seq) == [1, 2, 3, 4, 5])
    }

    /// Review major 4: a failed transfer schedules its own retry at the end of that batch's throttle window, so it
    /// never waits for a later context, activation or flush; one retry is pending at a time.
    @Test func aFailedTransferSchedulesOneRetryAfterItsThrottleWindow() {
        var throttle = WatchSyncThrottle()
        throttle.noteSent([4, 5], unacknowledged: [4, 5], now: start)
        #expect(throttle.retryAfterFailure(seq: 4, now: start.addingTimeInterval(10)) == 50)
        #expect(throttle.retryAfterFailure(seq: 5, now: start.addingTimeInterval(11)) == nil, "already pending")
        throttle.retryRan()
        // A batch whose window has passed, or one never sent here, retries at once or after one window.
        #expect(throttle.retryAfterFailure(seq: 4, now: start.addingTimeInterval(90)) == 0)
        throttle.retryRan()
        #expect(throttle.retryAfterFailure(seq: 9, now: start) == WatchSyncThrottle.interval)
        throttle.retryRan()
        #expect(throttle.retryAfterFailure(seq: nil, now: start) == nil, "not a batch")
    }

    /// What the retry sends when its timer fires: batch 4 failed and is due, batch 5 went out meanwhile and is
    /// still inside its own window, so the retry leaves it and asks for another at the end of that window.
    @Test func theRetrySendsOnlyTheBatchesWhoseWindowHasEnded() {
        var throttle = WatchSyncThrottle()
        throttle.noteSent([4], unacknowledged: [4], now: start)
        let delay = throttle.retryAfterFailure(seq: 4, now: start.addingTimeInterval(10))
        #expect(delay == 50)
        throttle.noteSent([5], unacknowledged: [4, 5], now: start.addingTimeInterval(30))
        let fires = start.addingTimeInterval(60)
        throttle.retryRan()
        let four = WatchBatch(installID: id, seq: 4, points: []), five = WatchBatch(installID: id, seq: 5, points: [])
        #expect(throttle.resendable([four, five], ackDeleted: false, now: fires).map(\.seq) == [4])
        #expect(throttle.retryAfterFailure(seq: 5, now: fires) == 30, "batch 5 is retried when its window ends")
    }

    /// A retry whose zone check could not be saved sends nothing. A flush passes over the batch, because it went out
    /// once, so the retry itself must run again; one is pending at a time.
    @Test func aRetryThatCouldSendNothingRunsAgain() {
        var throttle = WatchSyncThrottle()
        throttle.noteSent([4], unacknowledged: [4], now: start)
        #expect(throttle.retryAfterFailure(seq: 4, now: start.addingTimeInterval(10)) == 50)
        throttle.retryRan()
        #expect(throttle.unsent([batch(4)]).isEmpty)
        #expect(throttle.retryAfterInterruption() == WatchSyncThrottle.interval)
        #expect(throttle.retryAfterInterruption() == nil, "already pending")
        #expect(throttle.retryAfterFailure(seq: 4, now: start.addingTimeInterval(70)) == nil, "already pending")
        throttle.retryRan()
        let fires = start.addingTimeInterval(120)
        #expect(throttle.resendable([batch(4)], ackDeleted: false, now: fires).map(\.seq) == [4])
    }

    /// The watch clock is set back an hour. A batch sent before counts as sent at the first check after it, so it is
    /// held for one interval at most, not for the hour as well.
    @Test func aClockSetBackHoldsOutstandingBatchesForOneIntervalAtMost() {
        var throttle = WatchSyncThrottle()
        throttle.noteSent([4, 5], unacknowledged: [4, 5], now: start)
        let setBack = start.addingTimeInterval(-3600)
        let batches = [batch(4), batch(5)]
        #expect(throttle.resendable(batches, ackDeleted: false, now: setBack).isEmpty)
        throttle.noteSent([], unacknowledged: [4, 5], now: setBack)
        #expect(throttle.resendable(batches, ackDeleted: false, now: setBack.addingTimeInterval(59)).isEmpty)
        #expect(throttle.resendable(batches, ackDeleted: false, now: setBack.addingTimeInterval(60)).map(\.seq) == [4, 5])
    }

    @Test func aClockSetBackHoldsTheContextForOneIntervalAtMost() {
        var throttle = WatchSyncThrottle()
        let context = WatchContext(installID: id, state: .full, lastSeq: 6, ackedSeq: 3)
        throttle.notePublished(context, now: start)
        let setBack = start.addingTimeInterval(-3600)
        let published = [0, 59, 60, 61, 120].filter { seconds in
            throttle.publish(
                context, afterPhoneContext: true, phoneAck: nil, now: setBack.addingTimeInterval(seconds)) { _ in true }
        }
        #expect(published == [60, 120])
    }

    /// Two transfers fail after the clock was set back: one retry is pending, at most one interval away, and when
    /// it runs both batches are due.
    @Test func aClockSetBackLeavesOneRetryWithinOneInterval() {
        var throttle = WatchSyncThrottle()
        throttle.noteSent([4], unacknowledged: [4], now: start)
        throttle.noteSent([5], unacknowledged: [4, 5], now: start.addingTimeInterval(1))
        let setBack = start.addingTimeInterval(-3600)
        #expect(throttle.retryAfterFailure(seq: 4, now: setBack) == WatchSyncThrottle.interval)
        #expect(throttle.retryAfterFailure(seq: 5, now: setBack.addingTimeInterval(1)) == nil, "already pending")
        throttle.retryRan()
        let fires = setBack.addingTimeInterval(60)
        #expect(throttle.resendable([batch(4), batch(5)], ackDeleted: false, now: fires).map(\.seq) == [4, 5])
    }

    /// The clock is set back while a retry is pending. When it runs, the batch is not due by the new clock, so the
    /// retry asks for one more, a whole interval away.
    @Test func aRetryPendingWhenTheClockIsSetBackIsFollowedByOneMore() {
        var throttle = WatchSyncThrottle()
        throttle.noteSent([4], unacknowledged: [4], now: start)
        #expect(throttle.retryAfterFailure(seq: 4, now: start.addingTimeInterval(10)) == 50)
        let fires = start.addingTimeInterval(60 - 3600)
        throttle.retryRan()
        #expect(throttle.resendable([batch(4)], ackDeleted: false, now: fires).isEmpty)
        #expect(throttle.retryAfterFailure(seq: 4, now: fires) == WatchSyncThrottle.interval)
        #expect(throttle.retryAfterFailure(seq: 4, now: fires) == nil, "already pending")
        throttle.noteSent([], unacknowledged: [4], now: fires)
        throttle.retryRan()
        #expect(throttle.resendable([batch(4)], ackDeleted: false, now: fires.addingTimeInterval(60)).map(\.seq) == [4])
    }

    /// Issue 50: the phone shows Armed, the watch's Stopped context is refused by WatchConnectivity, and the next
    /// phone context's ack is caught up. The refused context is still due then; once accepted, an unchanged context
    /// follows the usual rules again.
    @Test func aRefusedContextStaysDueAfterTheNextHeartbeat() {
        var throttle = WatchSyncThrottle()
        let armed = WatchContext(installID: id, state: .dormant, lastSeq: 3, ackedSeq: 3)
        #expect(throttle.publish(armed, afterPhoneContext: false, phoneAck: nil, now: start) { _ in true })
        let stopped = WatchContext(installID: id, state: .stopped, lastSeq: 3, ackedSeq: 3)
        #expect(!throttle.publish(stopped, afterPhoneContext: false, phoneAck: nil, now: start.addingTimeInterval(1)) { _ in false })
        let caughtUp = WatchAck(installID: id, ackedSeq: 3)
        var submitted: [WatchContext] = []
        let accepted = throttle.publish(stopped, afterPhoneContext: true, phoneAck: caughtUp, now: start.addingTimeInterval(2)) {
            submitted.append($0)
            return true
        }
        #expect(accepted && submitted == [stopped])
        #expect(!throttle.publish(stopped, afterPhoneContext: true, phoneAck: caughtUp, now: start.addingTimeInterval(500)) { _ in
            Issue.record("an accepted, unchanged context is not sent again while the phone is caught up")
            return true
        })
        // Without a phone context (activation, a state change) it always goes out.
        #expect(throttle.publish(stopped, afterPhoneContext: false, phoneAck: nil, now: start.addingTimeInterval(501)) { _ in true })
    }
}
