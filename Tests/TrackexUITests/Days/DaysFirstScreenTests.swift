#if os(iOS) || os(macOS)
import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// #302: the Days list opens on one compact summary and the newest days, with every period and record still
/// reachable, and a thumbnail says whether it is waiting, empty or clipped.
@Suite("Days first screen")
struct DaysFirstScreenTests {
    @Test("One current-period row leads; the other period and the records are one expansion away")
    func compactPlan() {
        let plan = DaysSummaryPlan.make(updating: false)
        #expect(plan.headline == [.thisMonth])
        #expect(plan.more == [.thisYear, .longest, .fastest, .streak])
        #expect(Set(plan.headline + plan.more).count == 5)
    }

    @Test("While figures are updating the summary is one row and offers nothing to expand")
    func updatingPlan() {
        let plan = DaysSummaryPlan.make(updating: true)
        #expect(plan.headline == [.updating])
        #expect(plan.more.isEmpty)
    }

    // MARK: Thumbnails

    private let date = LocalDay(year: 2026, month: 11, day: 23)!
    private let zone = ZoneCircle(centre: Coordinate(latitude: 10.0045, longitude: 20), radiusMetres: 200)

    private func track(_ coordinates: [(Double, Double)]) -> DayTrack {
        DayTrack(date: date, lines: [TrackLine(
            coordinates: coordinates.map { Coordinate(latitude: $0.0, longitude: $0.1) }, source: .phone, meanSpeed: 2, visits: 1)])
    }

    @Test("Geometry that has not arrived is loading; once it is read the state follows the geometry")
    func states() {
        #expect(DayThumbnailState.resolve(content: nil, geometryPending: true) == .loading)
        #expect(DayThumbnailState.resolve(content: nil, geometryPending: false) == .noLine)
        #expect(DayThumbnailState.resolve(content: nil, geometryPending: true, geometryUnavailable: true) == .loading)
        #expect(DayThumbnailState.resolve(content: nil, geometryPending: false, geometryUnavailable: true) == .unavailable)
        #expect(DayThumbnailState.resolve(content: .init(fragments: [], clipped: false), geometryPending: true) == .noLine)
        #expect(DayThumbnailState.resolve(content: .init(fragments: [], clipped: true), geometryPending: false) == .hidden)
    }

    @Test("A route wholly inside a zone is hidden, not blank; a cut route is clipped; the rest are drawn")
    func buildStates() {
        let inside = DayTrack(date: date, lines: [TrackLine(
            coordinates: [Coordinate(latitude: 10.0044, longitude: 20), Coordinate(latitude: 10.0046, longitude: 20)],
            source: .phone, meanSpeed: 2, visits: 1)])
        let hidden = ThumbnailFragment.buildContent([date: inside], clipCircles: [zone])
        #expect(hidden[date]?.fragments.isEmpty == true)
        #expect(hidden[date]?.state == .hidden)

        let crossing = track([(10, 20), (10.009, 20)])
        let cut = ThumbnailFragment.buildContent([date: crossing], clipCircles: [zone])
        #expect(cut[date]?.state == .clipped)
        #expect((cut[date]?.fragments.count ?? 0) == 2)

        let plain = ThumbnailFragment.buildContent([date: crossing], clipCircles: [])
        #expect(plain[date]?.state == .drawn)
    }

    @Test("A day whose track has no line of two points has an entry saying so, not a missing one")
    func noDrawableSegment() {
        let single = track([(10, 20)])
        let built = ThumbnailFragment.buildContent([date: single], clipCircles: [])
        #expect(built[date]?.fragments.isEmpty == true)
        #expect(built[date]?.state == .noLine)
        let none = ThumbnailFragment.buildContent([date: DayTrack(date: date, lines: [])], clipCircles: [])
        #expect(none[date]?.state == .noLine)
    }

    @Test("A day a deleted area takes away whole is hidden, not without an entry")
    func purgedWhole() {
        let inside = track([(10.0044, 20), (10.0046, 20)])
        let area = PurgedArea(circle: zone, deletedAt: Date(timeIntervalSince1970: 1_800_000_000), confirmedAt: nil)
        let built = ThumbnailFragment.buildContent([date: inside], fetchedAt: .distantPast, clipCircles: [], purgedAreas: [area])
        #expect(built[date]?.state == .hidden)
    }

    @Test("The older build still leaves out days with nothing visible")
    func buildUnchanged() {
        let crossing = track([(10, 20), (10.009, 20)])
        #expect(ThumbnailFragment.build([date: crossing], clipCircles: []).count == 1)
        #expect(ThumbnailFragment.build([date: DayTrack(date: date, lines: [])], clipCircles: []).isEmpty)
    }

    @Test("Revisiting a month groups the same days; grouping is a pure function of the index")
    func groupingIsStable() {
        let days = (1...20).map { index -> DaySummary in
            DaySummary(
                date: LocalDay(year: 2026, month: 1 + index % 3, day: index)!, distanceMetres: 100,
                durationSeconds: 60, maxSpeed: 3, pointCount: 5)
        }
        #expect(DaysMonth.groups(days) == DaysMonth.groups(days.reversed()))
        #expect(DaysMonth.groups(days).flatMap(\.days).count == 20)
    }
}
#endif
