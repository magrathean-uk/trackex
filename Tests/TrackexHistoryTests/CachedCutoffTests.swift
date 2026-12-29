import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexHistory

/// An area's last affected day is converted once for a scrub snapshot, however many days it is compared with.
@Suite struct CachedCutoffTests {
    private let before = LocalDay("2028-02-28")!
    private let leap = LocalDay("2028-02-29")!
    private let after = LocalDay("2028-03-01")!

    /// 10:00 UTC on 28 February 2028 is midnight starting the leap day at UTC+14.
    private let midnight: TimeInterval = 1_835_344_800

    @Test(arguments: [false, true])
    func theCutOffIsConvertedOnceAndFollowsUTCPlus14(oneMillisecondEarly: Bool) {
        let deletedAt = Date(timeIntervalSince1970: midnight - (oneMillisecondEarly ? 0.001 : 0))
        let tombstone = HistoryTombstone(
            target: .area(deletedCircle), deletedAt: deletedAt, confirmedAt: deletedAt.addingTimeInterval(10))
        var conversions = 0
        let scrub = TombstoneScrub(tombstones: [tombstone]) { instant in
            conversions += 1
            return PurgedArea.latestDay(of: instant)
        }
        let items = [before, leap, after].map { DayTrackRecord(straightTrack($0)) }
        let pages = [5.0, 20.0].map { delay in
            PageRecord(
                cursor: nil, etag: "e", requestedAt: deletedAt.addingTimeInterval(delay), items: items, next: nil)
        }
        let scrubbed = pages.map { scrub.withUndone([]).tracks($0) }

        // Asked for before the confirmation: cut up to the last day the deletion reaches, in order.
        #expect(scrubbed[0].items.map(\.date) == [before, leap, after])
        #expect(scrubbed[0].items.map { $0.lines.count } == (oneMillisecondEarly ? [2, 1, 1] : [2, 2, 1]))
        // Asked for after it: the reply already reflects the deletion.
        #expect(scrubbed[1] == pages[1])
        #expect(scrub.areaClips(for: leap, requestedAt: pages[0].requestedAt).isEmpty == oneMillisecondEarly)
        #expect(scrub.areaClips(for: leap, requestedAt: pages[1].requestedAt).isEmpty)
        #expect(conversions == 1)
    }
}
