import Foundation
import Testing
@testable import TrackexCore

@Suite struct UploadBreakdownTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func anEmptyPhoneQueueWithWaitingWatchBatchesExplainsTheHeadline() {
        let breakdown = UploadBreakdown(watchBatchesWaiting: 2, outbox: OutboxStatus())
        #expect(breakdown.watchRow.value == "2 groups waiting")
        #expect(breakdown.phoneRow.value == "Nothing waiting")
        let note = breakdown.watchExplanation ?? ""
        #expect(note.contains("2 groups") && note.contains("queue on this iPhone is empty"))
    }

    @Test func anUnreadableWatchCountStaysUnknownAndAnUnreadableQueueIsNotZero() {
        let breakdown = UploadBreakdown(watchBatchesWaiting: nil, outbox: nil)
        #expect(breakdown.watchRow.value == "Unavailable")
        #expect(breakdown.phoneRow.value == "Unavailable")
        #expect(breakdown.deletionRow.value == "Unavailable")
        #expect(breakdown.watchExplanation == nil)
    }

    @Test func theQueueIsCalledEmptyOnlyWhenBothCountsAreKnown() {
        let waiting = OutboxStatus(pendingPoints: 4, queuedOperations: 1, lastUploadAt: t0)
        let held = OutboxStatus(
            pendingPoints: 3, quarantinedOperations: 1, quarantinedPoints: 3, lastUploadAt: t0)
        let deleting = OutboxStatus(queuedOperations: 1, pendingDeletions: 1, lastDeletionAcknowledgedAt: t0 + 60)
        for watch in [2, 0, nil] as [Int?] {
            for status in [nil, OutboxStatus(), waiting, held, deleting] as [OutboxStatus?] {
                let breakdown = UploadBreakdown(watchBatchesWaiting: watch, outbox: status)
                let note = breakdown.watchExplanation
                #expect((note != nil) == (watch == 2))
                #expect((note?.contains("is empty") == true) == (watch == 2 && status == OutboxStatus()))
                #expect((note?.contains("could not be read") == true) == (watch == 2 && status == nil))
                #expect(breakdown.deletionRow.value == (status.map { "\($0.pendingDeletions)" } ?? "Unavailable"))
                #expect((breakdown.phoneRow.value == "Unavailable") == (status == nil))
            }
        }
        #expect(UploadBreakdown(watchBatchesWaiting: 2, outbox: deleting).lastAcknowledgement == t0 + 60)
    }

    @Test func aPhoneReceiptClearsTheWatchWaitWhileTheHubUploadStillWaits() {
        let breakdown = UploadBreakdown(
            watchBatchesWaiting: 0, outbox: OutboxStatus(pendingPoints: 40, queuedOperations: 1))
        #expect(breakdown.watchRow.value == "Nothing waiting")
        #expect(breakdown.watchExplanation == nil)
        #expect(breakdown.phoneRow.value == "40 points, 1 upload")
    }

    @Test func refusedPointsAreNotCountedAsWaitingToo() {
        let status = OutboxStatus(
            pendingPoints: 5, queuedOperations: 2, quarantinedOperations: 1, quarantinedPoints: 3, pendingDeletions: 1)
        let breakdown = UploadBreakdown(watchBatchesWaiting: 0, outbox: status)
        #expect(breakdown.waitingPoints == 2)
        #expect(breakdown.queuedUploads == 1)
        #expect(breakdown.phoneRow.value == "2 points, 1 upload")
        #expect(breakdown.deletionRow.value == "1")
    }

    @Test func aDeletionAcknowledgementIsNotAPointUpload() {
        let deleted = OutboxStatus(lastUploadAt: nil, lastDeletionAcknowledgedAt: t0)
        let breakdown = UploadBreakdown(watchBatchesWaiting: 0, outbox: deleted)
        #expect(breakdown.lastAcknowledgement == t0)
        let both = UploadBreakdown(
            watchBatchesWaiting: 0, outbox: OutboxStatus(lastUploadAt: t0, lastDeletionAcknowledgedAt: t0 + 60))
        #expect(both.lastAcknowledgement == t0 + 60)
        let upload = UploadBreakdown(watchBatchesWaiting: 0, outbox: OutboxStatus(lastUploadAt: t0))
        #expect(upload.lastAcknowledgement == nil)
    }

    @Test func oneRetryGivesOneResultAndRequeueingAloneNeverClaimsAcceptance() {
        #expect(SendAgainState.result(moved: 2, after: OutboxStatus(pendingPoints: 4, queuedOperations: 2)) == .queued(points: 4))
        #expect(SendAgainState.result(moved: 2, after: OutboxStatus()) == .accepted)
        #expect(SendAgainState.result(moved: 1, after: OutboxStatus(pendingPoints: 3, quarantinedOperations: 1, quarantinedPoints: 3))
            == .refusedAgain(points: 3))
        #expect(SendAgainState.result(moved: 0, after: OutboxStatus(quarantinedPoints: 3)) == .nothingMoved)
        // An import undo went again while points of a deleted area stay held: the hub refused nothing.
        var held = OutboxStatus(pendingPoints: 3, queuedOperations: 1, quarantinedOperations: 1, quarantinedPoints: 3,
                                quarantineReasons: [OutboxStatus.deletedAreaCode], deletedAreaPoints: 3)
        #expect(SendAgainState.result(moved: 1, after: held) == .queued(points: 0))
        held.queuedOperations = 0
        #expect(SendAgainState.result(moved: 1, after: held) == .accepted)
        #expect(SendAgainState.result(moved: nil, after: nil) == .failed)
        // Unknown queue after a move: queued, not accepted.
        #expect(SendAgainState.result(moved: 1, after: nil) == .queued(points: 0))
        let queued = SendAgainState.finished(.queued(points: 4)).message ?? ""
        #expect(queued.contains("not confirmed") && !queued.contains("accepted"))
        #expect(SendAgainState.sending.isSending && SendAgainState.sending.message != nil)
        #expect(SendAgainState.finished(.failed).message?.contains("Could not") == true)
    }

    @Test func pointsOfADeletedAreaAreNeverCountedAsRefusedNextToAnotherRefusal() {
        // Only an import undo was sent and refused again: no point was refused, and nothing was confirmed.
        let undo = OutboxStatus(
            pendingPoints: 3, quarantinedOperations: 2, quarantinedPoints: 3,
            quarantineReasons: [OutboxStatus.deletedAreaCode, "invalid_request"], deletedAreaPoints: 3, quarantinedUndos: 1)
        let result = SendAgainState.result(moved: 1, after: undo)
        #expect(result == .refusedAgain(points: 0))
        let message = SendAgainState.finished(result).message ?? ""
        #expect(message.contains("import undo") && !message.contains("point") && !message.contains("confirmed"))

        // A batch refused again next to held points counts only its own points.
        let batch = OutboxStatus(
            pendingPoints: 5, quarantinedOperations: 2, quarantinedPoints: 5,
            quarantineReasons: [OutboxStatus.deletedAreaCode, "invalid_body"], deletedAreaPoints: 3)
        #expect(SendAgainState.result(moved: 1, after: batch) == .refusedAgain(points: 2))

        // A refused day delete is never sent again, so its reason next to held points is no new refusal.
        let delete = OutboxStatus(
            pendingPoints: 3, quarantinedOperations: 2, quarantinedPoints: 3,
            quarantineReasons: [OutboxStatus.deletedAreaCode, "invalid_request"], deletedAreaPoints: 3)
        #expect(SendAgainState.result(moved: 1, after: delete) == .accepted)
    }

    @Test func aLocalHubNeverImpliesAVPN() {
        #expect(!UploadBreakdown.unreachableNote(hubIsLocal: true).contains("VPN"))
        #expect(UploadBreakdown.unreachableNote(hubIsLocal: false).contains("If your hub needs a VPN"))
        #expect(UploadBreakdown.unreachableNote(hubIsLocal: nil).contains("If your hub needs a VPN"))
    }
}
