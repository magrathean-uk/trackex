import Foundation
import Testing
@testable import TrackexWatchSync

/// Two paired Watches and one reset: the first answer must not speak for the Watch that was not in use.
@Suite struct WatchEraseRecordTests {
    private let resetAt = Date(timeIntervalSince1970: 1_781_604_000)
    private let inUse = UUID(), other = UUID()

    private func reload(_ record: WatchEraseRecord) throws -> WatchEraseRecord {
        try JSONDecoder().decode(WatchEraseRecord.self, from: JSONEncoder().encode(record))
    }

    @Test func theSecondWatchIsRefusedAndAskedAgainAfterTheFirstReceipt() throws {
        let request = WatchErase(requestedAt: resetAt)
        var record = WatchEraseRecord(request: request, seenInstalls: [inUse, other])
        #expect(record.pending == request)
        #expect(record.verdict(install: other, oldestFix: nil, sentAt: resetAt.addingTimeInterval(5)) == .refuse)
        record.acknowledge(WatchErase.Receipt(id: request.id, erasedAt: resetAt.addingTimeInterval(10)))
        record = try reload(record)
        #expect(record.pending == nil)

        let later = resetAt.addingTimeInterval(86_400)
        // Its send time is new, but the install is one from before the reset.
        #expect(record.verdict(install: other, oldestFix: later, sentAt: later) == .eraseFirst(request))
        // An erased Watch comes back as a new install, whichever of the two it is.
        #expect(record.verdict(install: UUID(), oldestFix: later, sentAt: later) == .accept)
        #expect(record.verdict(install: nil, oldestFix: nil, sentAt: later) == .accept)
        #expect(record.verdict(install: UUID(), oldestFix: later, sentAt: resetAt) == .refuse)
    }

    /// A Watch the phone had no note of is recognised by fixes older than the reset.
    @Test func anUnknownInstallWithOldFixesHasToEraseFirst() {
        let request = WatchErase(requestedAt: resetAt)
        var record = WatchEraseRecord(request: request)
        record.acknowledge(WatchErase.Receipt(id: request.id, erasedAt: resetAt))
        let sent = resetAt.addingTimeInterval(600)
        #expect(record.verdict(install: other, oldestFix: resetAt.addingTimeInterval(-3600), sentAt: sent)
            == .eraseFirst(request))
        #expect(record.verdict(install: other, oldestFix: resetAt.addingTimeInterval(-60), sentAt: sent) == .accept)
    }

    /// The Watch in use has no Trackex app, so nobody confirms. The other one still has to erase.
    @Test func aResetWithoutAWatchAppStaysInForceForTheOtherWatch() throws {
        let request = WatchErase(requestedAt: resetAt)
        var record = WatchEraseRecord(request: request, seenInstalls: [other])
        record.settleWithoutWatch()
        record = try reload(record)
        #expect(record.pending == nil && record.receipt == nil)
        let sent = resetAt.addingTimeInterval(600)
        #expect(record.verdict(install: other, oldestFix: nil, sentAt: sent) == .eraseFirst(request))
        #expect(record.verdict(install: UUID(), oldestFix: sent, sentAt: sent) == .accept)
        #expect(record.verdict(install: UUID(), oldestFix: sent, sentAt: resetAt.addingTimeInterval(-1)) == .refuse)
    }

    @Test func aLaterResetKeepsTheInstallsOfTheEarlierOne() {
        let first = WatchEraseRecord(request: WatchErase(requestedAt: resetAt), seenInstalls: [other])
        let request = WatchErase(requestedAt: resetAt.addingTimeInterval(100))
        var second = WatchEraseRecord(request: request, after: first, seenInstalls: [inUse])
        second.acknowledge(WatchErase.Receipt(id: request.id, erasedAt: resetAt.addingTimeInterval(200)))
        for install in [inUse, other] {
            #expect(second.verdict(install: install, oldestFix: nil, sentAt: resetAt.addingTimeInterval(300))
                == .eraseFirst(request))
        }
    }

    /// The record as earlier builds wrote it: a request and its receipt.
    @Test func aRecordWithoutInstallsStillDecodes() throws {
        struct Earlier: Codable {
            var request: WatchErase
            var receipt: WatchErase.Receipt?
        }
        let request = WatchErase(requestedAt: resetAt)
        let receipt = WatchErase.Receipt(id: request.id, erasedAt: resetAt)
        let stored = try JSONEncoder().encode(Earlier(request: request, receipt: receipt))
        let record = try JSONDecoder().decode(WatchEraseRecord.self, from: stored)
        #expect(record.receipt == receipt)
        #expect(record.verdict(install: other, oldestFix: resetAt, sentAt: resetAt.addingTimeInterval(1)) == .accept)
    }
}
