import Foundation
import Testing
import TrackexCore
@testable import TrackexHistory

@Suite struct HistorySavedDaysTests {
    /// DAYS-FAST: the saved copy of an index read, without asking the hub; nil until one is saved.
    @Test func theSavedDaysAreReadWithoutTheHub() async throws {
        let rig = try Rig()
        #expect(await rig.history.savedDays(from: day1, to: day10) == nil)
        await rig.hub.setDays([.init(nil, [summary(day1), summary(day2)], nil, "d-1")])
        let served = try await rig.history.days(from: day1, to: day10)
        let asked = await rig.hub.requests.count
        let saved = try #require(await rig.relaunched().savedDays(from: day1, to: day10))
        #expect(saved.origin == .cache)
        #expect(saved.value == served.value)
        #expect(saved.fetchedAt == served.fetchedAt)
        #expect(await rig.hub.requests.count == asked, "the hub was asked")
        #expect(await rig.history.savedDays(from: day1, to: day2) == nil, "another range is another copy")
    }
}
