import Foundation
import Testing
import TrackexCore

@Suite("The alert for uploads that have failed for a day")
struct UploadOutageTests {
    private let start = Date(timeIntervalSince1970: outboxNoon)
    private let waiting = OutboxStatus(pendingPoints: 12, queuedOperations: 1)

    @Test func anOutageSchedulesOneAlertADayAfterItsStart() {
        var outage = UploadOutage()
        #expect(outage.note(status: waiting, unreachableSince: nil, now: start) == .none, "waiting is not an outage")
        #expect(outage.note(status: waiting, unreachableSince: start, now: start + 60)
            == .schedule(start + UploadOutage.delay))
        #expect(outage.note(status: waiting, unreachableSince: start, now: start + 120) == .none)
        #expect(!outage.isOverdue(now: start + UploadOutage.delay - 1))
        #expect(outage.isOverdue(now: start + UploadOutage.delay))
        #expect(outage.note(status: waiting, unreachableSince: start, now: start + UploadOutage.delay * 3) == .none,
                "one alert for the whole outage")
    }

    /// The outbox forgets since when it cannot reach the hub; the day must not begin again with every launch.
    @Test func aRelaunchKeepsTheStart() throws {
        var outage = UploadOutage()
        _ = outage.note(status: waiting, unreachableSince: start, now: start)
        var relaunched = try JSONDecoder().decode(UploadOutage.self, from: JSONEncoder().encode(outage))
        #expect(relaunched.note(status: waiting, unreachableSince: nil, now: start + 3600) == .none)
        #expect(relaunched.note(status: waiting, unreachableSince: start + 7200, now: start + 7200) == .none)
        #expect(relaunched.since == start)
    }

    @Test func aConfirmedUploadOrAnEmptyQueueEndsItAndTheNextOutageAlertsAgain() {
        var outage = UploadOutage()
        _ = outage.note(status: waiting, unreachableSince: start, now: start)
        var confirmed = waiting
        confirmed.lastUploadAt = start - 60
        #expect(outage.note(status: confirmed, unreachableSince: start, now: start + 60) == .none, "an earlier upload")
        confirmed.lastUploadAt = start + 90
        #expect(outage.note(status: confirmed, unreachableSince: nil, now: start + 100) == .cancel)
        #expect(!outage.isOverdue(now: start + UploadOutage.delay * 2))

        let later = start + 7200
        #expect(outage.note(status: confirmed, unreachableSince: later, now: later) == .schedule(later + UploadOutage.delay))
        // What is left is held back, not waiting.
        let held = OutboxStatus(pendingPoints: 3, quarantinedOperations: 1, quarantinedPoints: 3)
        #expect(outage.note(status: held, unreachableSince: later, now: later + 60) == .cancel)
        #expect(outage.note(status: held, unreachableSince: later, now: later + 120) == .none)
    }

    @Test func anUnreadableQueueChangesNothing() {
        var outage = UploadOutage()
        _ = outage.note(status: waiting, unreachableSince: start, now: start)
        #expect(outage.note(status: nil, unreachableSince: nil, now: start + 60) == .none)
        #expect(outage.since == start)
    }
}
