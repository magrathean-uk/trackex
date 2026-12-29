import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// Where `RecordingCut` puts its line starts, and which earlier routes a preview looks through.
@Suite struct RecordingCutTests {
    private static func point(_ seconds: Double, side: Int = 0) -> Point {
        Point(
            timestamp: Date(timeIntervalSince1970: march1 + seconds), utcOffsetMinutes: 0,
            latitude: 10 + seconds * 0.000_025, longitude: -30 + Double(side) * 0.000_05, altitude: nil,
            horizontalAccuracy: -1, speed: -1, course: -1, source: .gpx)
    }

    private static func milliseconds(_ seconds: Double) -> Int64 {
        Int64((march1 + seconds) * 1000)
    }

    @Test func eachLineStartGoesWithTheFirstPointThatWouldJoinIt() {
        let held = [100.0, 1_000].map { HeldRecordingPoint(Self.point($0)) }
        // The second point has the time of a held one in another place, so it is left out.
        let cut = RecordingCut([80.0, 90, 100, 990].map { Self.point($0, side: 1) }, beside: held)
        #expect(cut.points.count == 3 && cut.overlapping == 1)
        #expect(cut.lines == [
            .init(milliseconds: Self.milliseconds(100), writtenWith: 0),
            .init(milliseconds: Self.milliseconds(1_000), writtenWith: 2)
        ])
        let whole = CommittingCut(cut).points
        #expect(whole.block(0..<2).lines == [.init(milliseconds: Self.milliseconds(100), writtenWith: 0)])
        #expect(whole.block(2..<3).lines == [.init(milliseconds: Self.milliseconds(1_000), writtenWith: 0)])
    }

    private static func previewed(_ routes: [[Double]]) -> PreviewedPoints {
        var seen = PreviewedPoints()
        for (side, times) in routes.enumerated() {
            let points = times.map { point($0, side: side) }
            seen.add(RecordingCut(points, beside: []), stored: points.map { StoredPointKey($0) })
        }
        return seen
    }

    /// The shortcut for a span past every earlier route: taken only when it starts strictly later.
    @Test(arguments: [
        [[0.0, 10, 20]],
        [[0, 100], [10, 20]],
        [[500, 510], [0, 10]],
        [[0, 20], [20, 30]]
    ])
    func onlyALaterSpanSkipsTheEarlierRoutes(routes: [[Double]]) {
        let seen = Self.previewed(routes)
        let end = Self.milliseconds(routes.joined().max() ?? 0)
        #expect(!PreviewedPoints().reaches(end))
        #expect(seen.reaches(end - 1) && seen.reaches(end))
        #expect(!seen.reaches(end + 1))
        let all = routes.joined().map(Self.milliseconds).sorted()
        for first in [all[0], end - 1, end, end + 1] {
            let found = seen.points(from: first, through: end + 1_000, with: [])
            #expect(found.map(\.milliseconds) == all.filter { $0 >= first })
        }
    }

    /// Touching, nested, reversed and at the segment gap: the preview says what the commits then do.
    @Test(arguments: [
        [[0.0, 10, 20], [20, 30]],
        [[0, 100], [40, 50]],
        [[500, 510], [0, 10]],
        [[0, 20], [200, 210]],
        [[0, 20], [201, 210]],
        [[0, 20], [381, 390], [200, 210]]
    ])
    func thePreviewMatchesTheCommits(routes: [[Double]]) async throws {
        let store = try PhoneStore.inMemory()
        var seen = PreviewedPoints()
        var cuts: [(overlapping: Int, receipt: PointSinkReceipt)] = []
        for (side, times) in routes.enumerated() {
            var tally = ImportPreviewTally(seen: seen)
            let points = times.map { Self.point($0, side: side) }
            try await tally.add(points, origin: .gpx(routeID: "\(side)"), skipped: 0, previewer: store.pointSink)
            seen = tally.seen
            cuts.append((tally.preview.overlapping, tally.preview.receipt))
        }
        for (side, times) in routes.enumerated() {
            let points = times.map { Self.point($0, side: side) }
            let cut = try await RecordingCut.committing(points, source: .gpx, to: store.pointSink)
            var receipt = PointSinkReceipt()
            if !cut.points.isEmpty {
                receipt = try await store.pointSink.commit(cut.points, origin: .gpx(routeID: "\(side)"), endOfStream: true)
            }
            #expect(cut.overlapping == cuts[side].overlapping)
            #expect(receipt == cuts[side].receipt)
        }
    }
}
