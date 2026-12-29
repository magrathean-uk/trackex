import CoreGraphics
import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

@Suite("Map simplification level")
struct MapSimplificationTests {
    @Test("The coarsest level whose tolerance fits one screen point", arguments: [
        (0.5, 0), (1.99, 0), (2, 0), (7.9, 0), (8, 1), (24.9, 1), (25, 2), (59, 2), (60, 3), (5000, 3)
    ])
    func level(metresPerPoint: Double, expected: Int) {
        #expect(MapSimplification.level(metresPerPoint: metresPerPoint) == expected)
    }

    @Test("Unusable zoom values fall back to full detail")
    func invalid() {
        #expect(MapSimplification.level(metresPerPoint: 0) == 0)
        #expect(MapSimplification.level(metresPerPoint: -3) == 0)
        #expect(MapSimplification.level(metresPerPoint: .nan) == 0)
        #expect(MapSimplification.coarsest == 3)
    }
}

@Suite("Map hit test")
struct MapHitTestTests {
    private let days = [
        DayTrack(date: MapFixture.day("2026-01-01"), lines: [MapFixture.line([(-500, 0), (500, 0)])]),
        DayTrack(date: MapFixture.day("2026-01-02"), lines: [
            MapFixture.line([(-500, 100), (500, 100)]), MapFixture.line([(2000, 2000), (2100, 2000)])
        ])
    ]

    @Test("The nearest line wins, measured to the segment between vertices")
    func nearest() {
        #expect(MapHitTest.day(at: MapFixture.coordinate(0, 30), toleranceMetres: 60, in: days, clipCircles: [])
            == MapFixture.day("2026-01-01"))
        #expect(MapHitTest.day(at: MapFixture.coordinate(0, 70), toleranceMetres: 60, in: days, clipCircles: [])
            == MapFixture.day("2026-01-02"))
        #expect(MapHitTest.day(at: MapFixture.coordinate(2050, 2010), toleranceMetres: 20, in: days, clipCircles: [])
            == MapFixture.day("2026-01-02"))
    }

    @Test("Days that are equally near tie to the newest day, whatever the order they arrive in")
    func newestWinsTies() {
        let same = [(-500.0, 0.0), (500.0, 0.0)]
        let nearlySame = [(-500.0, 2.0), (500.0, 2.0)]
        let farther = [(-500.0, 40.0), (500.0, 40.0)]
        let days = [
            DayTrack(date: MapFixture.day("2026-02-01"), lines: [MapFixture.line(same)]),
            DayTrack(date: MapFixture.day("2026-05-01"), lines: [MapFixture.line(nearlySame)]),
            DayTrack(date: MapFixture.day("2026-09-01"), lines: [MapFixture.line(farther)])
        ]
        let tap = MapFixture.coordinate(0, 0)
        #expect(MapHitTest.day(at: tap, toleranceMetres: 60, in: days, clipCircles: []) == MapFixture.day("2026-05-01"))
        #expect(MapHitTest.day(at: tap, toleranceMetres: 60, in: Array(days.reversed()), clipCircles: [])
            == MapFixture.day("2026-05-01"))
        // A day clearly nearer than the rest still beats a newer, further one.
        #expect(MapHitTest.day(at: MapFixture.coordinate(0, 39), toleranceMetres: 60, in: days, clipCircles: [])
            == MapFixture.day("2026-09-01"))
    }

    @Test("Zoomed out, days a few tens of metres apart still tie to the newest; zoomed in they do not")
    func tieSlackScalesWithTolerance() {
        let days = [
            DayTrack(date: MapFixture.day("2026-02-01"), lines: [MapFixture.line([(-5000, 0), (5000, 0)])]),
            DayTrack(date: MapFixture.day("2026-05-01"), lines: [MapFixture.line([(-5000, 20), (5000, 20)])]),
            DayTrack(date: MapFixture.day("2026-03-01"), lines: [MapFixture.line([(-5000, -15), (5000, -15)])])
        ]
        let tap = MapFixture.coordinate(0, -3)
        // Tolerance 500 m (slack 125 m): the nearest line is 3 m away, the others 12 m and 23 m.
        #expect(MapHitTest.day(at: tap, toleranceMetres: 500, in: days, clipCircles: []) == MapFixture.day("2026-05-01"))
        // Tolerance 20 m (slack 5 m): the 23 m line is out of reach and the 12 m line outside the slack.
        #expect(MapHitTest.day(at: tap, toleranceMetres: 20, in: days, clipCircles: []) == MapFixture.day("2026-02-01"))
    }

    @Test("Beyond the tolerance, inside a clip circle or with no tolerance nothing is hit")
    func misses() {
        let zone = ZoneCircle(centre: MapFixture.coordinate(0, 0), radiusMetres: 50)
        #expect(MapHitTest.day(at: MapFixture.coordinate(0, -40), toleranceMetres: 30, in: days, clipCircles: []) == nil)
        #expect(MapHitTest.day(at: MapFixture.coordinate(10, 5), toleranceMetres: 60, in: days, clipCircles: [zone]) == nil)
        #expect(MapHitTest.day(at: MapFixture.coordinate(0, 0), toleranceMetres: 0, in: days, clipCircles: []) == nil)
        #expect(MapHitTest.day(at: MapFixture.coordinate(0, 0), toleranceMetres: 60, in: [], clipCircles: []) == nil)
    }
}

@Suite("Map speed legend")
struct MapSpeedLegendTests {
    @Test("The strip's edge labels are the band edges in the system unit: km/h, or rounded mph")
    func edgeLabels() {
        #expect(SpeedBandScale.edgeLabels(locale: Locale(identifier: "de_DE")) == ["7", "15", "35", "90"])
        #expect(SpeedBandScale.edgeLabels(locale: Locale(identifier: "en_IE")) == ["7", "15", "35", "90"])
        #expect(SpeedBandScale.edgeLabels(locale: Locale(identifier: "en_GB")) == ["4", "9", "22", "56"])
        #expect(SpeedBandScale.edgeLabels(locale: Locale(identifier: "en_US")) == ["4", "9", "22", "56"])
        // Equal-width bands: the edges sit at the joins.
        #expect((0..<4).map(SpeedBandScale.edgeLocation) == [0.2, 0.4, 0.6, 0.8])
    }

    @MainActor
    @Test("The key's widths are the shipped ones, and the expanded key is wider than the collapsed one")
    func widths() {
        #expect(MapSpeedLegend.collapsedWidthAtLarge == 174)
        #expect(MapSpeedLegend.expandedWidthAtLarge == 292)
        #expect(MapSpeedLegend.collapsedWidthAtLarge < MapSpeedLegend.expandedWidthAtLarge)
    }

    @Test("Each band row reads its typical range in the system unit")
    func ranges() {
        let metric = Locale(identifier: "de_DE")
        let metricEdges = SpeedBandScale.preciseEdgeLabels(locale: metric)
        #expect(SpeedBand.allCases.map { SpeedBandRows.range($0, edges: metricEdges, locale: metric) }
            == ["Under 7 km/h", "7 to <15 km/h", "15 to <35 km/h", "35 to <90 km/h", "90+ km/h"])
        let uk = Locale(identifier: "en_GB")
        let ukEdges = SpeedBandScale.preciseEdgeLabels(locale: uk)
        #expect(SpeedBand.allCases.map { SpeedBandRows.range($0, edges: ukEdges, locale: uk) }
            == ["Under 4.3 mph", "4.3 to <9.3 mph", "9.3 to <21.7 mph", "21.7 to <55.9 mph", "55.9+ mph"])
        #expect(SpeedBand.allCases.map(\.name) == ["Walk", "Run", "Cycle", "Drive", "Fast"])
    }

    @Test("VoiceOver hears the unit, every mode with its boundaries and the unknown-speed colour")
    func spoken() {
        let metric = Locale(identifier: "de_DE")
        #expect(MapSpeedLegend.spokenTitle(locale: metric) == "Route speed, kilometres per hour")
        #expect(MapSpeedLegend.spokenTitle(locale: Locale(identifier: "en_GB")) == "Route speed, miles per hour")
        #expect(MapSpeedLegend.spokenScale(locale: metric) == "Typical speeds: Walk under 7, Run 7 to under 15, "
            + "Cycle 15 to under 35, Drive 35 to under 90, Fast 90 and over. Amber: no speed recorded.")
        let us = Locale(identifier: "en_US")
        #expect(SpeedBandRows.rowSpoken(.fast, edges: SpeedBandScale.preciseEdgeLabels(locale: us), locale: us)
            == "Fast, 55.9 miles per hour and over")
        #expect(SpeedBandRows.rowSpoken(.run, edges: SpeedBandScale.preciseEdgeLabels(locale: metric), locale: metric)
            == "Run, 7 to under 15 kilometres per hour")
    }

    @Test("The ranges read the edge labels they are given, so one set serves every band")
    func rangesUseTheGivenEdges() {
        let edges = ["a", "b", "c", "d"], metric = Locale(identifier: "de_DE")
        #expect(SpeedBand.allCases.map { SpeedBandRows.range($0, edges: edges, locale: metric) }
            == ["Under a km/h", "a to <b km/h", "b to <c km/h", "c to <d km/h", "d+ km/h"])
        #expect(SpeedBand.allCases.map { SpeedBandRows.rangeSpoken($0, edges: edges) }
            == ["under a", "a to under b", "b to under c", "c to under d", "d and over"])
        #expect(SpeedBand.allCases.map { SpeedBandRows.rowSpoken($0, edges: edges, locale: metric) }
            == ["Walk, under a kilometres per hour", "Run, a to under b kilometres per hour",
                "Cycle, b to under c kilometres per hour", "Drive, c to under d kilometres per hour",
                "Fast, d kilometres per hour and over"])
    }

    @Test("The legend's miles rule is DayFormat's")
    func milesRule() {
        for identifier in ["en_GB", "en_US", "en_IE", "de_DE", "fr_FR", "ja_JP"] {
            let locale = Locale(identifier: identifier)
            let miles = SpeedBandScale.edgeLabels(locale: locale) == ["4", "9", "22", "56"]
            #expect(DayFormat.usesMiles(locale) == miles, "\(identifier)")
        }
    }
}
