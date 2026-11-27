import Foundation
import Testing
import TrackexCore
@testable import TrackexHistory

@Suite struct HistorySavedDaysTests {
    @Test(arguments: [true, false])
    func anOlderSuccessOnlyReplacesTheCacheWhenTheLaterReadDidNotSave(laterSucceeds: Bool) async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("fixtures/history/valid/overland-batch--zone-day.json")
        let point = try #require(OverlandCodec.decodePoints(Data(contentsOf: fixture)).first)
        let day = point.day
        let initial = summary(day)
        var older = initial
        if !laterSucceeds { older.pointCount += 1 }
        var newer = initial
        newer.pointCount += 2

        let rig = try Rig(cacheDeadline: .seconds(30))
        await rig.hub.setDays([.init(nil, [initial], nil, "initial")])
        _ = try await rig.history.days(from: day, to: day)
        if !laterSucceeds { await rig.hub.setDays([.init(nil, [older], nil, "older")]) }
        await rig.hub.hold()
        let earlier = Task { try await rig.history.days(from: day, to: day) }
        await rig.hub.waitUntilParked(1)
        await rig.hub.pass()
        await rig.hub.setDays([.init(nil, [newer], nil, "newer")])
        if !laterSucceeds { await rig.hub.setFailure(.unreachable) }
        let later = try? await rig.history.days(from: day, to: day)
        #expect(later?.origin == (laterSucceeds ? .hub : .cache))
        await rig.hub.setFailure(nil)
        await rig.hub.release()
        let earlierReply = try await earlier.value
        #expect(earlierReply.origin == .hub)
        #expect(earlierReply.value == [older])

        let saved = try #require(await rig.relaunched().savedDays(from: day, to: day))
        #expect(saved.value == [laterSucceeds ? newer : older])
    }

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
