import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

@Suite struct AckTrackerTests {
    private let install = UUID()

    private func key(_ seq: Int, _ id: UUID? = nil) -> WatchBatchKey { WatchBatchKey(installID: id ?? install, seq: seq) }

    @Test func laterBatchFirstHoldsAckAtTheGap() throws {
        var tracker = AckTracker()
        #expect(tracker.ackedSeq(installID: install) == 0)
        #expect(try tracker.record(key(2)) == .recorded(ackedSeq: 0))
        #expect(tracker.contains(key(2)))
        #expect(!tracker.contains(key(1)))
        #expect(try tracker.record(key(1)) == .recorded(ackedSeq: 2))
        #expect(tracker.ackedSeq(installID: install) == 2)
    }

    @Test func repeatedBatchIsANoOp() throws {
        var tracker = AckTracker()
        _ = try tracker.record(key(1))
        let before = tracker
        #expect(try tracker.record(key(1)) == .repeated(ackedSeq: 1))
        #expect(tracker == before)
        _ = try tracker.record(key(3))
        #expect(try tracker.record(key(3)) == .repeated(ackedSeq: 1))
    }

    @Test func advancesOverEveryContiguousSequenceAfterAGapCloses() throws {
        var tracker = AckTracker()
        for seq in [5, 3, 4, 2] { #expect(try tracker.record(key(seq)).ackedSeq == 0) }
        #expect(try tracker.record(key(1)).ackedSeq == 5)
        #expect(try tracker.record(key(7)).ackedSeq == 5)
        #expect(try tracker.record(key(6)).ackedSeq == 7)
    }

    @Test func installsAreIndependent() throws {
        var tracker = AckTracker()
        let other = UUID()
        _ = try tracker.record(key(1))
        _ = try tracker.record(key(2, other))
        #expect(tracker.ackedSeq(installID: install) == 1)
        #expect(tracker.ackedSeq(installID: other) == 0)
        #expect(!tracker.contains(key(1, other)))
    }

    @Test func sequenceZeroIsRefused() {
        var tracker = AckTracker()
        #expect(throws: AckTrackerError.invalidSeq(0)) { try tracker.record(key(0)) }
        #expect(tracker == AckTracker())
    }

    @Test func survivesEncoding() throws {
        var tracker = AckTracker()
        for seq in [1, 2, 4] { _ = try tracker.record(key(seq)) }
        let restored = try JSONDecoder().decode(AckTracker.self, from: JSONEncoder().encode(tracker))
        #expect(restored == tracker)
        var copy = restored
        #expect(try copy.record(key(3)).ackedSeq == 4)
    }
}
