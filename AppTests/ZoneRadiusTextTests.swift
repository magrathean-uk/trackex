import Foundation
import Testing
import TrackexUI

/// One radius text for the zone list, the editor and first run; it follows the region like every other distance.
@Suite struct ZoneRadiusTextTests {
    private let metric = Locale(identifier: "de_DE")
    private let uk = Locale(identifier: "en_GB")
    private let us = Locale(identifier: "en_US")

    @Test func aMetricRegionReadsMetresThenKilometres() {
        #expect(ZoneRadiusText.short(149.6, locale: metric) == "150 m")
        #expect(ZoneRadiusText.short(1000, locale: metric) == "1 km")
        #expect(ZoneRadiusText.short(1520, locale: metric) == "1,52 km")
        #expect(ZoneRadiusText.spoken(1000, locale: metric) == "1 kilometre")
    }

    @Test func aRegionWithMilesReadsYardsOrFeetThenMiles() {
        #expect(ZoneRadiusText.short(150, locale: uk) == "164 yd" && ZoneRadiusText.short(150, locale: us) == "492 ft")
        #expect(ZoneRadiusText.short(1500, locale: uk) == "0.93 mi" && ZoneRadiusText.short(1500, locale: us) == "0.93 mi")
        #expect(ZoneRadiusText.spoken(150, locale: us) == "492 feet")
    }
}
