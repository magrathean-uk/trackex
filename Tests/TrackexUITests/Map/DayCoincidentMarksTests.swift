#if os(iOS) || os(macOS)
import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// #304: sparse routes. A trip that ends where it began gets one combined mark at the true position; a lone point
/// has no line and no mark; ends that differ keep their two marks.
@Suite("Day sparse route marks")
struct DayCoincidentMarksTests {
    private func shown(_ east: [Double]) -> [Point] {
        east.enumerated().map { ChartsFixture.point(Double($0.offset) * 30, east: $0.element) }
    }

    @Test("An out-and-back to the same place gets one combined mark at the start")
    func outAndBack() throws {
        let points = shown([0, 40, 0])
        let marks = DayTripMark.marks(of: points, recorded: points, areas: [])
        #expect(marks.count == 1)
        let mark = try #require(marks.first)
        #expect(mark.kind == .startAndEnd)
        #expect(mark.coordinate == points[0].coordinate)
    }

    @Test("Ends a few metres apart still count as one place; ends far apart keep two marks")
    func tolerance() {
        let near = shown([0, 100, 4])
        #expect(DayTripMark.marks(of: near, recorded: near, areas: []).map(\.kind) == [.startAndEnd])
        let apart = shown([0, 100, 60])
        #expect(DayTripMark.marks(of: apart, recorded: apart, areas: []).map(\.kind) == [.start, .end])
    }

    @Test("A single point draws no mark, and no points draw none")
    func onePoint() {
        let one = shown([0])
        #expect(DayTripMark.marks(of: one, recorded: one, areas: []).isEmpty)
        #expect(DayTripMark.marks(of: [], recorded: [], areas: []).isEmpty)
    }

    @Test("A combined mark keeps clear of the deleted areas of both of its ends")
    func combinedKeepsClear() throws {
        let points = shown([0, 40, 0])
        let area = PurgedArea(
            circle: ZoneCircle(centre: Coordinate(latitude: 51.5, longitude: 0), radiusMetres: 100),
            deletedAt: ChartsFixture.start.addingTimeInterval(3600), confirmedAt: nil)
        let marks = DayTripMark.marks(of: points, recorded: points, areas: [area])
        let mark = try #require(marks.first)
        #expect(mark.kind == .startAndEnd)
        #expect(mark.keepClear == [area.circle])
    }

    @Test("A trip with an end cut by an area keeps only its real end")
    func cutEndHasNoCombinedMark() {
        var points = shown([0, 40, 0])
        points[2].cutAfter = true
        let marks = DayTripMark.marks(of: points, recorded: points, areas: [])
        #expect(marks.map(\.kind) == [.start])
    }
}
#endif
