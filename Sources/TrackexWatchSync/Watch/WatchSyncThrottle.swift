import Foundation

/// How often the watch answers a phone context (interface 7, DEC-056), so a phone that cannot move its
/// acknowledgement, a build 10 phone that ignores the floor among them, does not cause a resend storm.
///
/// - Republish: when a phone context's ack is null, for another install or below the watch's floor, the watch
///   republishes its context (with the floor) at most once every `interval`. A context the watch has not sent yet
///   always goes out.
/// - Resend: a resend triggered by a phone context sends a batch at most once every `interval`, unless that
///   context's ack deleted a batch. Activation and newly sealed batches are sent at once (`noteSent`).
/// - Flush: without a phone context, only batches not sent since launch go out (`unsent`).
/// - Retry: a failed batch transfer schedules its own resend at the end of that batch's window
///   (`retryAfterFailure`), so no batch waits for a later context, activation or flush.
///
/// The times are the watch's own clock. When that is set back, whatever was sent before counts as sent at the first
/// publish, resend or failure afterwards (`rebase`), so nothing waits longer than one `interval` from there.
///
/// In memory only: a relaunch starts with nothing throttled.
public struct WatchSyncThrottle: Sendable {
    public static let interval: TimeInterval = 60

    private let interval: TimeInterval
    private var lastPublished: WatchContext?
    private var lastPublishedAt: Date?
    private var lastSentAt: [Int: Date] = [:]
    private var retryPending = false

    public init(interval: TimeInterval = WatchSyncThrottle.interval) {
        self.interval = interval
    }

    /// The phone has not caught up with the watch's floor: its ack is null, for another install, or lower. With a
    /// floor of 0 there is nothing the phone could raise.
    public static func phoneIsBehind(_ ack: WatchAck?, installID: UUID, floor: Int) -> Bool {
        guard floor > 0 else { return false }
        guard let ack, ack.installID == installID else { return true }
        return ack.ackedSeq < floor
    }

    /// After a phone context: whether to publish `context`. A changed context always goes out; an unchanged one
    /// only when the phone is behind its floor and the last publish is at least `interval` old.
    public func shouldPublish(_ context: WatchContext, phoneAck: WatchAck?, now: Date) -> Bool {
        if context != lastPublished { return true }
        guard Self.phoneIsBehind(phoneAck, installID: context.installID, floor: context.ackedSeq ?? 0) else { return false }
        return lastPublishedAt.map { now.timeIntervalSince($0) >= interval } ?? true
    }

    /// Publishes `context` through `submit`, after a phone context (`afterPhoneContext`, with its `phoneAck`) only
    /// when `shouldPublish` allows, and records it only when `submit` reports that WatchConnectivity accepted it: a
    /// refused context stays due for the next heartbeat. Returns whether it was accepted.
    @discardableResult
    public mutating func publish(
        _ context: WatchContext, afterPhoneContext: Bool, phoneAck: WatchAck?, now: Date, submit: (WatchContext) -> Bool
    ) -> Bool {
        rebase(to: now)
        if afterPhoneContext, !shouldPublish(context, phoneAck: phoneAck, now: now) { return false }
        guard submit(context) else { return false }
        notePublished(context, now: now)
        return true
    }

    /// Records a context that went out for any reason.
    public mutating func notePublished(_ context: WatchContext, now: Date) {
        lastPublished = context
        lastPublishedAt = now
    }

    /// After a phone context: the batches to resend now. All of them when the context's ack deleted a batch,
    /// otherwise those not sent within `interval`. Call `noteSent` after it, also when nothing went out.
    public func resendable(_ batches: [WatchBatch], ackDeleted: Bool, now: Date) -> [WatchBatch] {
        guard !ackDeleted else { return batches }
        return batches.filter { batch in
            lastSentAt[batch.seq].map { now.timeIntervalSince($0) >= interval } ?? true
        }
    }

    /// At a flush without a phone context: the batches not sent since launch, which are the newly sealed ones and any
    /// WatchConnectivity did not take. One delivered but not acknowledged waits for the phone's next context, an
    /// activation or a retry: until the phone app runs, another copy only queues behind the first.
    public func unsent(_ batches: [WatchBatch]) -> [WatchBatch] {
        batches.filter { lastSentAt[$0.seq] == nil }
    }

    /// After a failed transfer of batch `seq`: the delay until its retry, the end of its window (at once when that has
    /// passed). Nil for a transfer that is not a batch, or while a retry is already pending; that retry resends
    /// the unacknowledged batches without an outstanding transfer whose window has ended (`resendable`), and
    /// asks for another retry for one still inside its window. Call `retryRan` when it runs.
    public mutating func retryAfterFailure(seq: Int?, now: Date) -> TimeInterval? {
        guard let seq, !retryPending else { return nil }
        retryPending = true
        rebase(to: now)
        let due = (lastSentAt[seq] ?? now).addingTimeInterval(interval)
        return max(0, due.timeIntervalSince(now))
    }

    public mutating func retryRan() { retryPending = false }

    /// After a retry that could send nothing, because the queue could not be saved or its zones kept changing: the
    /// delay until the next one. Nil when a failure meanwhile scheduled a retry already.
    public mutating func retryAfterInterruption() -> TimeInterval? {
        guard !retryPending else { return nil }
        retryPending = true
        return interval
    }

    /// Records the batches that went out, if any; forgets those no longer unacknowledged.
    public mutating func noteSent(_ seqs: [Int], unacknowledged: [Int], now: Date) {
        rebase(to: now)
        for seq in seqs { lastSentAt[seq] = now }
        let keep = Set(unacknowledged)
        lastSentAt = lastSentAt.filter { keep.contains($0.key) }
    }

    /// A time ahead of `now` is from before the clock was set back; kept, it would hold its window open until the clock
    /// had caught up.
    private mutating func rebase(to now: Date) {
        lastPublishedAt = lastPublishedAt.map { min($0, now) }
        lastSentAt = lastSentAt.mapValues { min($0, now) }
    }
}
