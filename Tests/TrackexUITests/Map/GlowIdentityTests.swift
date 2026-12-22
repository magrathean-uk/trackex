#if os(iOS) || os(macOS)
import Foundation
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

/// #300: a same-base update must redraw a line whose interior or cut changed although its ends, count and speed did not.
@Suite struct GlowIdentityTests {
    private let day = LocalDay("2026-06-14")!

    private func line(_ points: [(Double, Double)], cut: [ZoneCircle] = [], speed: Double? = 1) -> TrackLine {
        TrackLine(
            coordinates: points.map { Coordinate(latitude: $0.0, longitude: $0.1) }, source: .phone, meanSpeed: speed,
            visits: 1, cutAt: cut)
    }

    private func content(_ lines: [TrackLine], revision: Int) -> GlowOverlayContent {
        GlowOverlayContent(days: [DayTrack(date: day, lines: lines)], clipCircles: [], revision: revision)
    }

    @Test func aMovedMiddleVertexIsAChangedArea() throws {
        let before = content([line([(10, 10), (10.01, 10.02), (10.02, 10.02)])], revision: 1)
        let after = content([line([(10, 10), (10.015, 10.0), (10.02, 10.02)])], revision: 2)
        let areas = try #require(after.changedAreas(from: before))
        #expect(areas.count == 2, "old and new ink both repaint")
        #expect(areas.contains { $0.contains(before.entries[0].bounds.origin) || $0.intersects(before.entries[0].bounds) })
    }

    @Test func aChangedCutIsAChangedAreaAndIdenticalLinesAreNot() throws {
        let zone = ZoneCircle(centre: Coordinate(latitude: 10.01, longitude: 10.01), radiusMetres: 50)
        let plain = line([(10, 10), (10.01, 10.01), (10.02, 10.02)])
        let cut = line([(10, 10), (10.01, 10.01), (10.02, 10.02)], cut: [zone])
        let before = content([plain, plain], revision: 1)
        #expect(try #require(content([plain, plain], revision: 2).changedAreas(from: before)).isEmpty)
        #expect(try #require(content([plain, cut], revision: 3).changedAreas(from: before)).count == 2)
    }

    @Test func aCancelledComparisonRepaintsNothingAndAnswersNil() {
        let before = content([line([(10, 10), (10.01, 10.02), (10.02, 10.02)])], revision: 1)
        let after = content([line([(10, 10), (10.015, 10.0), (10.02, 10.02)])], revision: 2)
        #expect(after.changedAreas(from: before, cancelled: { true }) == nil)
    }

    @Test func aSourceOrVisitChangeIsAChangedArea() throws {
        let a = line([(10, 10), (10.02, 10.02)])
        var b = a
        b.source = .watch
        #expect(try #require(content([b], revision: 2).changedAreas(from: content([a], revision: 1))).count == 2)
    }

    /// Preparation cost on a large update: one comparison pass, off the main actor, repainting only the changed lines.
    @Test func aLargeUpdateRepaintsOnlyTheChangedLines() throws {
        var lines: [TrackLine] = []
        for i in 0..<2_000 {
            let south = Double(i % 40) * 0.1, west = Double(i / 40) * 0.1
            var points: [(Double, Double)] = []
            for step in 0..<20 { points.append((south + Double(step) * 0.001, west + Double(step) * 0.001)) }
            lines.append(line(points))
        }
        let before = content(lines, revision: 1)
        lines[1_234].coordinates[7].latitude += 0.0004
        let after = content(lines, revision: 2)
        let areas = try #require(after.changedAreas(from: before))
        #expect(areas.count == 2)
    }
}
#endif
