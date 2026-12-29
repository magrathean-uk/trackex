#if os(iOS) || os(macOS)
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

/// #296: taps, the return control and the fit use the parts of each line that are drawn.
@MainActor
@Suite struct VisibleRouteTests {
    private let older = LocalDay("2026-06-10")!
    private let newer = LocalDay("2026-06-12")!

    private func p(_ east: Double, _ north: Double) -> Coordinate { MapFixture.coordinate(east, north) }

    private func track(_ day: LocalDay, _ points: [(Double, Double)]) -> DayTrack {
        DayTrack(date: day, lines: [MapFixture.line(points)])
    }

    private func hit(_ tap: Coordinate, _ days: [DayTrack], zone: [ZoneCircle] = [], tolerance: Double = 22) -> LocalDay? {
        MapHitTest.day(at: tap, toleranceMetres: tolerance, in: days, clipCircles: zone)
    }

    // MARK: Local lines

    @Test func aTapJustOutsideAMaskCannotSelectAHiddenStretch() {
        let zone = ZoneCircle(centre: p(0, 0), radiusMetres: 100)
        // A short line wholly inside the mask: drawn nowhere, though 50 m from a tap just outside the mask.
        let underMask = track(older, [(-30, 60), (30, 60)])
        let visible = track(newer, [(-300, 118), (300, 118)])
        #expect(hit(p(0, 110), [underMask], zone: [zone], tolerance: 60) == nil)
        #expect(hit(p(0, 110), [underMask], zone: [], tolerance: 60) == older, "the same line is a hit without the mask")
        #expect(hit(p(0, 110), [underMask, visible], zone: [zone], tolerance: 60) == newer)
    }

    @Test func aHiddenStretchNeverMakesADayNearer() {
        // The older line runs under the mask 17 m from the tap and leaves it 30 m to the east; the newer is 33 m away.
        let zone = ZoneCircle(centre: p(0, 0), radiusMetres: 100)
        let through = track(older, [(-30, 95), (30, 95), (30, 300)])
        let beside = track(newer, [(-300, 145), (300, 145)])
        // The visible part of the older line, 30 m away, ties with the newer line (15 m of slack), and the newest wins.
        #expect(hit(p(0, 112), [through, beside], zone: [zone], tolerance: 60) == newer)
        #expect(hit(p(0, 112), [through, beside], zone: [], tolerance: 60) == older, "17 m away without the mask")
    }

    @Test func nearestVisibleLineWinsAndNearTiesKeepTheNewestDay() {
        let near = track(older, [(-200, 5), (200, 5)])
        let nearer = track(newer, [(-200, -20), (200, -20)])
        #expect(hit(p(0, 0), [near, nearer]) == older, "5 m beats 20 m, though the newer day is within tolerance")
        // Within the tie slack (a quarter of the tolerance, at least 3 m) the newest wins.
        let tied = track(newer, [(-200, -8), (200, -8)])
        #expect(hit(p(0, 0), [near, tied]) == newer)
    }

    @Test func aGapBetweenTwoLinesIsNotAConnector() {
        let day = DayTrack(date: newer, lines: [MapFixture.line([(-200, 0), (-30, 0)]), MapFixture.line([(30, 0), (200, 0)])])
        #expect(hit(p(0, 0), [day], tolerance: 22) == nil)
        #expect(hit(p(-20, 0), [day], tolerance: 22) == newer)
    }

    // MARK: Tiles and layers

    private let zoom: Int32 = 16
    private var tap: Coordinate { Coordinate(latitude: 10, longitude: -30) }
    private var metresPerPoint: Double { 1 }
    private var tolerance: Double { metresPerPoint * RouteTileHitTest.tolerancePoints }

    private func world(_ c: Coordinate, z: Int32) -> (x: Double, y: Double) {
        let size = Double(Int64(1) << z) * 512
        let radians = c.latitude * .pi / 180
        return ((c.longitude + 180) / 360 * size, (1 - log(tan(radians) + 1 / cos(radians)) / .pi) / 2 * size)
    }

    private struct Home {
        var key: RouteTileKey, px: Int, py: Int
    }

    private func home() -> Home {
        let w = world(tap, z: zoom)
        let key = RouteTileKey(z: zoom, x: Int32(w.x / 512), y: Int32(w.y / 512))!
        return Home(key: key, px: Int(w.x) - Int(key.x) * 512, py: Int(w.y) - Int(key.y) * 512)
    }

    @Test func aStandInAncestorIsHitOnlyInsideTheQuadrantsItStandsIn() throws {
        // A tap 8 pixels west of the line between two tiles of one parent, so both are wanted.
        let parent = try #require(home().key.ancestor(levels: 1))
        let west = try #require(RouteTileKey(z: zoom, x: parent.x * 2, y: parent.y * 2))
        let east = try #require(RouteTileKey(z: zoom, x: parent.x * 2 + 1, y: parent.y * 2))
        let size = Double(Int64(1) << zoom) * 512
        let boundaryTap = Coordinate(
            latitude: atan(sinh(.pi * (1 - 2 * (Double(west.y) * 512 + 200) / size))) * 180 / .pi,
            longitude: (Double(west.x) * 512 + 504) / size * 360 - 180)
        let middle = LocalDay("2026-06-11")!
        // In the parent's pixels, half as fine, the tap is at (252, 100): one line under it, one across the boundary.
        let coarse = RouteTileFixture.detail(parent, days: [middle, older], [
            [246, 100, 254, 100, 1, 0], [259, 90, 259, 110, 0, 0]
        ])
        let near = RouteTileFixture.detail(west, days: [newer], [[490, 206, 511, 206, 0, 1]])
        var cache: [RouteTileKey: RouteTile] = [parent: coarse, west: near]
        func hits() -> [LocalDay] {
            RouteTileHitTest.hits(at: boundaryTap, toleranceMetres: tolerance, tiles: { cache[$0] }, clipCircles: [])
                .map(\.day).sorted()
        }
        func day() -> LocalDay? {
            RouteTileHitTest.day(at: boundaryTap, toleranceMetres: tolerance, tiles: { cache[$0] }, clipCircles: [])
        }
        // The parent stands in for the missing eastern tile alone: its line under the tap is not drawn.
        #expect(hits() == [middle, newer])
        #expect(day() == newer, "the detailed tile's line, 6 pixels away")
        // Without the detailed tile the parent stands in there too.
        cache[west] = nil
        #expect(hits() == [older, middle])
        #expect(day() == older)
        // With the eastern tile loaded instead, the parent is drawn in the west alone.
        cache[east] = RouteTileFixture.detail(east, days: [newer], [[400, 400, 410, 410, 0, 1]])
        #expect(hits() == [older])
    }

    @Test func aTileSegmentUnderAMaskIsNotHitAndTheVisibleOneIs() {
        let spot = home()
        let (key, px, py) = (spot.key, spot.px, spot.py)
        let tile = RouteTileFixture.detail(key, days: [older, newer], [
            [px - 5, py + 6, px + 5, py + 6, 0, 1],  // 6 m south of the tap, hidden by the zone below
            [px - 40, py - 18, px + 40, py - 18, 1, 1]  // 18 m north, visible
        ])
        let cache = [key: tile]
        func hits(_ zones: [ZoneCircle]) -> [LocalDay] {
            RouteTileHitTest.hits(at: tap, toleranceMetres: tolerance, tiles: { cache[$0] }, clipCircles: zones).map(\.day).sorted()
        }
        #expect(hits([]) == [older, newer])
        // A zone centred 20 m south of the tap, radius 15 m: covers the near segment, leaves the tap outside it.
        let metresPerDegree = Contract.earthRadiusMetres * .pi / 180
        let zone = ZoneCircle(
            centre: Coordinate(latitude: tap.latitude - 20 / metresPerDegree, longitude: tap.longitude), radiusMetres: 15)
        #expect(MapHitTest.distance(tap, zone.centre) > zone.radiusMetres)
        #expect(hits([zone]) == [newer])
    }

    @Test func tilesAndLocalLinesAreComparedTogetherNearestFirst() {
        let spot = home()
        let (key, px, py) = (spot.key, spot.px, spot.py)
        let hubNear = RouteTileFixture.detail(key, days: [older], [[px - 20, py + 2, px + 20, py + 2, 0, 1]])
        let cache = [key: hubNear]
        let local = [DayTrack(date: newer, lines: [TrackLine(
            coordinates: [Coordinate(latitude: tap.latitude + 0.00012, longitude: tap.longitude - 0.001),
                          Coordinate(latitude: tap.latitude + 0.00012, longitude: tap.longitude + 0.001)],
            source: .phone, meanSpeed: 1, visits: 1)])]  // about 13 m north
        let hubHits = RouteTileHitTest.hits(at: tap, toleranceMetres: tolerance, tiles: { cache[$0] }, clipCircles: [])
        let localHits = MapHitTest.hits(at: tap, toleranceMetres: tolerance, in: local, clipCircles: [])
        #expect(hubHits.count == 1 && localHits.count == 1)
        let chosen = MapHitTest.choose(hubHits + localHits, toleranceMetres: tolerance)
        #expect(chosen == older, "the 2 m hub line is nearer than the 13 m local one")
        #expect(MapHitTest.choose(localHits, toleranceMetres: tolerance) == newer)
    }

    // MARK: Return control and fit

    @Test func aLineWithVisibleEndsAndAHiddenMiddleFramesBothEnds() {
        let zone = ZoneCircle(centre: p(0, 0), radiusMetres: 100)
        let content = GlowOverlayContent(
            days: [track(newer, [(-400, 0), (400, 0)])], clipCircles: [zone], revision: 1)
        let bounds = content.visibleBounds
        let wholeLine = content.bounds
        #expect(!bounds.isNull)
        #expect(bounds.width < wholeLine.width + 1)
        // The hidden middle does not shrink the frame below the two visible ends.
        #expect(bounds.width > wholeLine.width * 0.95)
    }

    @Test func aWhollyHiddenRouteFramesNothing() {
        let zone = ZoneCircle(centre: p(0, 0), radiusMetres: 500)
        let content = GlowOverlayContent(days: [track(newer, [(-100, 0), (100, 0)])], clipCircles: [zone], revision: 1)
        #expect(content.visibleBounds.isNull)
        #expect(!content.bounds.isNull)
        #expect(GlowOverlayContent.bounds(of: [track(newer, [(-100, 0), (100, 0)])], clipCircles: [zone]).isNull)
    }

    @Test func theReturnControlIgnoresSegmentsUnderAMask() {
        let zone = ZoneCircle(centre: p(0, 0), radiusMetres: 100)
        let masks = DayRouteFraming.masks(for: [zone])
        let line = MapFixture.line([(-60, 0), (60, 0)])
        // The view: 60 m either side of the zone's centre, wholly inside the mask.
        let point = MKMapPoint(CLLocationCoordinate2D(latitude: p(0, 0).latitude, longitude: p(0, 0).longitude))
        let perMetre = MKMapPointsPerMeterAtLatitude(p(0, 0).latitude)
        let rect = MKMapRect(x: point.x - 60 * perMetre, y: point.y - 60 * perMetre, width: 120 * perMetre, height: 120 * perMetre)
        #expect(MapOverlayDriver.reaches(line, rect, masks: []))
        #expect(!MapOverlayDriver.reaches(line, rect, masks: masks), "wholly hidden: nothing drawn in view")
        // A view over the line's visible stretch east of the mask is reached.
        let east = MKMapRect(x: point.x + 200 * perMetre, y: point.y - 60 * perMetre, width: 120 * perMetre, height: 120 * perMetre)
        let through = MapFixture.line([(-300, 0), (300, 0)])
        #expect(MapOverlayDriver.reaches(through, east, masks: masks))
        #expect(MapOverlayDriver.reaches(through, rect, masks: []), "unmasked, the middle reaches the view")
        #expect(!MapOverlayDriver.reaches(through, rect, masks: masks), "the middle is hidden")
    }
}
#endif
