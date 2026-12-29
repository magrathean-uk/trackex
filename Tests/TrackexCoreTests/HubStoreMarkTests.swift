import Testing
@testable import TrackexCore

@Suite struct HubStoreMarksTests {
    @Test func noReplyWithAMarkGivesNone() {
        #expect(HubStoreMarks().latest == nil)
    }

    @Test func aRepeatedMarkStaysTheLatest() {
        let marks = HubStoreMarks()
        let mark = HubStoreMark(instance: "aaaa", deletions: 3)
        marks.record(mark)
        marks.record(mark)
        #expect(marks.latest == mark)
    }

    /// A restored hub answers with a lower count or another instance: the newest arrival counts, not the largest.
    @Test func theNewestArrivalWinsOverAHigherCount() {
        let marks = HubStoreMarks()
        marks.record(HubStoreMark(instance: "aaaa", deletions: 9))
        marks.record(HubStoreMark(instance: "aaaa", deletions: 2))
        #expect(marks.latest == HubStoreMark(instance: "aaaa", deletions: 2))
        marks.record(HubStoreMark(instance: "bbbb", deletions: 0))
        #expect(marks.latest == HubStoreMark(instance: "bbbb", deletions: 0))
    }
}
