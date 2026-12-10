#if os(iOS) || os(macOS)
import CoreGraphics
import Foundation
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

/// APP-01: a Day after an area purge whose zone was removed. A mark is drawn only at a real start or end of
/// recording, never at an end the purge made, and never within reach of a deleted area that applies to the
/// point; a genuine later trip at the same place keeps its mark. Synthetic points only.
@MainActor
@Suite("Day trip marks and deleted areas")
struct DayTripMarkPrivacyTests {
    /// The deleted area, 3 km east of the fixture origin (clear of the stub's active 50 m zone there).
    private let x0 = 3000.0
    private var area: PurgedArea {
        PurgedArea(
            circle: ZoneCircle(centre: coordinate(0, 0), radiusMetres: 100),
            deletedAt: ChartsFixture.start.addingTimeInterval(3600), confirmedAt: nil)
    }

    private func coordinate(_ east: Double, _ north: Double) -> Coordinate {
        let metresPerDegree = ChartsFixture.metresPerDegree
        return Coordinate(
            latitude: 51 + north / metresPerDegree,
            longitude: (x0 + east) / (metresPerDegree * cos(51 * .pi / 180)))
    }

    private func point(_ seconds: Double, _ east: Double, _ north: Double) -> Point {
        let c = coordinate(east, north)
        return Point(
            timestamp: ChartsFixture.start.addingTimeInterval(seconds), utcOffsetMinutes: 0, latitude: c.latitude,
            longitude: c.longitude, altitude: nil, horizontalAccuracy: 5, speed: 10, course: -1, source: .phone,
            event: nil, breakBefore: false)
    }

    /// Trip 1 crosses the area (its points inside are purged, leaving two ends the purge made); trip 2 really ends
    /// 1 m outside it; both before the purge. Trip 3, after it, really starts where trip 2 ended.
    private func points(withLaterTrip: Bool) -> [Point] {
        let east: [Double] = [-1000, -800, -600, -400, -200, -101, -50, 0, 50, 150, 300, 500, 700, 900, 1000]
        var points = east.enumerated().map { point(Double($0.offset) * 10, $0.element, 0) }
        let north: [Double] = [-1000, -800, -600, -400, -200, -101]
        points += north.enumerated().map { point(2000 + Double($0.offset) * 10, 0, $0.element) }
        if withLaterTrip {
            points += north.reversed().enumerated().map { point(7200 + Double($0.offset) * 10, 0, $0.element) }
        }
        return points
    }

    private func load(withLaterTrip: Bool) async -> DayModel {
        let history = ChartsHistory(points: points(withLaterTrip: withLaterTrip))
        await history.purgeWhileReadingDay([area])
        let model = DayModel(
            day: LocalDay("2027-01-15")!, history: history, deletions: ChartsDeletions(script: []))
        await model.load()
        return model
    }

    /// The grey level the Day overlay paints at `east`, `north` at 10 m a screen point.
    private func lit(_ model: DayModel, _ east: Double, _ north: Double) throws -> UInt8 {
        let renderer = DayOverlayRenderer(overlay: GlowOverlay(), renderer: GlowRenderCore())
        renderer.show(DayOverlayContent(
            day: model.day, lines: model.lines.filter { $0.coordinates.count >= 2 }, clipCircles: model.clipCircles,
            marks: model.tripMarks))
        let projection = MapPointProjection(origin: MKMapRect.world.origin)
        let zoomScale = 1 / (10 * MKMapPointsPerMeterAtLatitude(51))
        let target = projection.point(for: coordinate(east, north))
        let size = 64
        let context = try #require(CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.translateBy(x: CGFloat(size / 2), y: CGFloat(size / 2))
        context.scaleBy(x: zoomScale, y: zoomScale)
        context.translateBy(x: -target.x, y: -target.y)
        renderer.draw(MKMapRect.world, zoomScale: zoomScale, in: context)
        let data = try #require(context.data)
        return data.load(fromByteOffset: (size / 2) * context.bytesPerRow + size / 2, as: UInt8.self)
    }

    private func has(_ model: DayModel, _ kind: DayTripMark.Kind, at east: Double, _ north: Double) -> Bool {
        let place = coordinate(east, north)
        return model.tripMarks.contains { $0.kind == kind && abs($0.coordinate.latitude - place.latitude) < 1e-9
            && abs($0.coordinate.longitude - place.longitude) < 1e-9 }
    }

    @Test("No mark at an end the purge made, none reaching into the deleted area")
    func marksKeepOutOfTheDeletedArea() async throws {
        let model = await load(withLaterTrip: false)
        #expect(model.clipCircles.allSatisfy { $0 != area.circle }, "the zone is gone")
        #expect(!has(model, .end, at: -101, 0), "trip 1's cut end is no trip end")
        #expect(!has(model, .start, at: 150, 0), "trip 1's cut start is no trip start")
        #expect(has(model, .start, at: -1000, 0) && has(model, .end, at: 1000, 0))
        // Inside the area, where a mark at either end would paint but the lines' rounded halos (37.5 m) do not
        // reach: nothing, neither from trip 1's cut end nor from trip 2's real end 1 m outside.
        #expect(try lit(model, -68, 33) == 0)
        #expect(try lit(model, 33, -68) == 0)
        #expect(try lit(model, 0, 0) == 0)
    }

    @Test("A later trip from the same place keeps its start mark")
    func aLaterTripKeepsItsMark() async throws {
        let model = await load(withLaterTrip: true)
        #expect(has(model, .start, at: 0, -101), "recorded after the purge")
        #expect(!has(model, .end, at: -101, 0))
        #expect(model.tripMarks.contains { $0.kind == .start && $0.keepClear.isEmpty }, "no deleted area applies to it")
        #expect(try lit(model, -68, 33) == 0, "trip 1's cut end stays unmarked")
    }

    /// APP-01: the Day read comes back already scrubbed, so the raw crossing is gone; a deleted detour left both
    /// surviving ends west of the area. The scrub's cut flags carried from the read keep both ends unmarked.
    @Test("No mark at either end a deleted detour left on the same side")
    func detourEndsCarryNoMark() {
        let raw = [point(0, -500, 0), point(10, -200, 0), point(20, 0, 0), point(30, -210, 0), point(40, -520, 0)]
        let read = PurgedArea.scrub(raw, areas: [area])
        let marks = DayTripMark.marks(of: read, recorded: read, areas: [area])
        let atCut = marks.filter { mark in
            [read[1], read[2]].contains { $0.coordinate == mark.coordinate }
        }
        #expect(atCut.isEmpty, "\(atCut)")
        #expect(marks.count == 2, "the real start and end stay marked")
    }
}
#endif
