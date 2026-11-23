import CoreGraphics
import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

@Suite("Map period filter")
struct MapPeriodFilterTests {
    private let days = ["2024-12-31", "2025-01-01", "2025-01-31", "2025-02-01", "2026-11-13"].map(MapFixture.day)

    @Test("Each period contains exactly the days of its year, month or day")
    func contains() {
        let anchor = MapFixture.day("2025-01-31")
        #expect(days.filter(MapPeriodFilter(period: .allTime).contains).count == days.count)
        #expect(days.filter(MapPeriodFilter(period: .year, anchor: anchor).contains).map(\.description)
            == ["2025-01-01", "2025-01-31", "2025-02-01"])
        #expect(days.filter(MapPeriodFilter(period: .month, anchor: anchor).contains).map(\.description)
            == ["2025-01-01", "2025-01-31"])
        #expect(days.filter(MapPeriodFilter(period: .day, anchor: anchor).contains).map(\.description)
            == ["2025-01-31"])
        #expect(days.filter(MapPeriodFilter(period: .month, anchor: nil).contains).isEmpty)
    }

    @Test("Stepping skips periods without data and returns nil past either end")
    func stepping() {
        let month = MapPeriodFilter(period: .month, anchor: MapFixture.day("2025-02-01"))
        #expect(month.stepped(-1, through: days) == MapFixture.day("2025-01-31"))
        #expect(month.stepped(1, through: days) == MapFixture.day("2026-11-13"))
        let year = MapPeriodFilter(period: .year, anchor: MapFixture.day("2024-12-31"))
        #expect(year.stepped(-1, through: days) == nil)
        #expect(year.stepped(1, through: days) == MapFixture.day("2025-01-01"))
        #expect(MapPeriodFilter(period: .allTime, anchor: days[0]).stepped(1, through: days) == nil)
        #expect(MapPeriodFilter(period: .day, anchor: nil).stepped(1, through: days) == nil)
    }

    @Test("Titles name the selected period")
    func titles() {
        let anchor = MapFixture.day("2026-11-13")
        #expect(MapPeriodFilter(period: .allTime, anchor: anchor).title == "All time")
        #expect(MapPeriodFilter(period: .year, anchor: anchor).title == "2026")
        #expect(MapPeriodFilter(period: .month, anchor: anchor).title.contains("2026"))
        #expect(MapPeriodFilter(period: .day, anchor: anchor).title.contains("13"))
        #expect(MapPeriodFilter(period: .day, anchor: nil).title == "Day")
    }
}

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
    @Test("The legend samples the renderer's own speed colours from end to end")
    func matchesRenderer() {
        let stops = MapSpeedLegend.stops
        #expect(stops.first?.location == 0)
        #expect(stops.last?.location == 1)
        #expect(stops.first?.colour == TTRoute.speedColour(0))
        #expect(stops.last?.colour == TTRoute.speedColour(TTRoute.speedScaleTop))
    }

    @Test("Ticks sit at their ramp positions, in the locale's unit")
    func ticks() {
        let kmh = MapSpeedLegend.tickSpeeds(locale: Locale(identifier: "de_DE"))
        #expect(kmh.map { ($0 * 3.6).rounded() } == [5, 20, 50, 100])
        #expect(MapSpeedLegend.tickSpeeds(locale: Locale(identifier: "en_US")).map { ($0 * 2.236_936).rounded() } == [5, 10, 30, 60])
        let positions = kmh.map(MapSpeedLegend.tickLocation)
        #expect(positions == positions.sorted() && positions.allSatisfy { $0 > 0 && $0 < 1 })
        #expect(abs(positions[3] - (100 / 3.6 / 36).squareRoot()) < 1e-5)
    }

    @Test("Labels use the locale's road speed unit")
    func labels() {
        #expect(MapSpeedLegend.label(35, locale: Locale(identifier: "de_DE")) == "126 km/h")
        #expect(MapSpeedLegend.label(35, locale: Locale(identifier: "en_US")) == "78 mph")
    }

    @Test("The heading names the unit and the ticks are bare numbers, as in the mockup")
    func headingAndTicks() {
        let metric = Locale(identifier: "en_IE")
        #expect(MapSpeedLegend.title(locale: metric) == "Speed, km/h")
        #expect(MapSpeedLegend.title(locale: Locale(identifier: "en_US")) == "Speed, mph")
        #expect(MapSpeedLegend.tickSpeeds(locale: metric).map { MapSpeedLegend.tickText($0, locale: metric) }
            == ["5", "20", "50", "100"])
        let us = Locale(identifier: "en_US")
        #expect(MapSpeedLegend.tickSpeeds(locale: us).map { MapSpeedLegend.tickText($0, locale: us) } == ["5", "10", "30", "60"])
    }

    @Test("VoiceOver hears the ramp's real ends: zero and the top of the scale, in the locale's unit")
    func spokenEnds() {
        #expect(MapSpeedLegend.accessibilityText(locale: Locale(identifier: "de_DE"))
            == "Speed colours from violet at 0 km/h to pale yellow at 130 km/h")
        #expect(MapSpeedLegend.accessibilityText(locale: Locale(identifier: "en_US"))
            == "Speed colours from violet at 0 mph to pale yellow at 81 mph")
    }

    @Test("Tick labels never overlap: close ones are dropped, the end ones pulled inside")
    func ticksDoNotOverlap() {
        let metric = Locale(identifier: "de_DE")
        let us = Locale(identifier: "en_US")
        for locale in [metric, us] {
            let ticks = MapSpeedLegend.tickSpeeds(locale: locale).map {
                (location: MapSpeedLegend.tickLocation($0), text: MapSpeedLegend.tickText($0, locale: locale))
            }
            // From a narrow card at the largest text size to a wide one at the default size.
            for (width, character) in [(CGFloat(140), CGFloat(20)), (260, 20), (200, 7), (320, 22), (90, 22)] {
                let placed = MapSpeedLegend.tickPlacements(ticks, width: width, characterWidth: character)
                #expect(!placed.isEmpty)
                var lastRight = -CGFloat.infinity
                for place in placed {
                    let half = CGFloat(ticks[place.index].text.count) * character / 2
                    #expect(place.centre - half >= lastRight)
                    lastRight = place.centre + half
                }
            }
        }
        // At the default size on the 200 pt card every tick stays.
        let kmh = MapSpeedLegend.tickSpeeds(locale: metric).map {
            (location: MapSpeedLegend.tickLocation($0), text: MapSpeedLegend.tickText($0, locale: metric))
        }
        #expect(MapSpeedLegend.tickPlacements(kmh, width: 176, characterWidth: 7).count == 4)
        // Where 5 and 10 mph would touch, one of them goes.
        let mph = MapSpeedLegend.tickSpeeds(locale: us).map {
            (location: MapSpeedLegend.tickLocation($0), text: MapSpeedLegend.tickText($0, locale: us))
        }
        #expect(MapSpeedLegend.tickPlacements(mph, width: 160, characterWidth: 20).count < 4)
    }
}
