import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// #75: a purged area keeps clipping geometry recorded before the purge, also once its zone is removed, and never
/// a route recorded later. Synthetic tracks only.
@MainActor
@Suite("Map purge clip")
struct MapPurgeClipTests {
    private let zone = ZoneCircle(centre: MapFixture.coordinate(0, 0), radiusMetres: 100)

    /// Whether what the map draws (each day's lines, cut by its clip circles) passes inside `circle`.
    private func drawsInside(_ model: MapModel, _ circle: ZoneCircle, on day: LocalDay) -> Bool {
        var inner = circle
        inner.radiusMetres *= 0.9
        return model.allDays.filter { $0.date == day }.flatMap(\.lines).contains { line in
            CircleClip.outside(line.coordinates, circles: model.clipCircles).contains { piece in
                zip(piece, piece.dropFirst()).contains { CircleClip.crosses(from: $0, to: $1, circle: inner) }
            }
        }
    }

    @Test("Geometry loaded before an offline purge loses the interior when the zone is removed while it is fresh")
    func staleGeometryStaysClippedAfterTheZoneIsRemoved() async {
        let day = MapFixture.day("2026-05-01")
        let history = MapStubHistory(levels: [3: [DayTrack(date: day, lines: [MapFixture.line([(-1000, 0), (1000, 0)])])]])
        let zones = MapStubZones(emissions: [[Zone(id: UUID(), name: "Home", circle: zone)], []])
        let model = MapModel(history: history, zones: zones)
        await model.load()
        await history.setPurgedAreas([PurgedArea(circle: zone, deletedAt: Date(), confirmedAt: nil)])
        await model.followZones(untilApplied: 2)

        #expect(!model.clipCircles.contains(zone), "the zone is gone")
        #expect(!drawsInside(model, zone, on: day), "the purged interior stays hidden")
        #expect(!model.allDays.isEmpty, "the outside parts stay")
    }

    @Test("A day after the purge, or a read after the hub confirmed it, is not clipped by the purged area")
    func laterRoutesAreNotClipped() async {
        let before = MapFixture.day("2026-05-01")
        let after = MapFixture.day("2026-06-01")
        let lines = [MapFixture.line([(-1000, 0), (1000, 0)])]
        let history = MapStubHistory(levels: [3: [DayTrack(date: before, lines: lines), DayTrack(date: after, lines: lines)]])
        let deletedAt = Date(timeIntervalSince1970: 1_778_000_000)  // 2026-05-05
        await history.setPurgedAreas([PurgedArea(circle: zone, deletedAt: deletedAt, confirmedAt: nil)])
        let model = MapModel(history: history, zones: nil)
        await model.load()
        #expect(drawsInside(model, zone, on: after), "recorded after the purge")
        #expect(!drawsInside(model, zone, on: before))

        await history.setPurgedAreas([PurgedArea(circle: zone, deletedAt: deletedAt, confirmedAt: deletedAt)])
        await model.reload()
        #expect(drawsInside(model, zone, on: before), "a reply read after the confirmation already reflects it")
    }

    /// APP-06: unsent points read before a purge are drawn from the last tile refresh; once the purged area is
    /// known and its zone removed, with no refresh run since (the hub refresh still waiting), the pending layer
    /// loses the interior too, in tile mode and without it.
    @Test("Pending points read before a purge lose the interior once its zone is removed")
    func pendingTracksStayClippedAfterTheZoneIsRemoved() async {
        let day = MapFixture.day("2026-05-01")
        let pending = [DayTrack(date: day, lines: [MapFixture.line([(-1000, 0), (1000, 0)])])]
        for tilesOn in [false, true] {
            let levels = tilesOn ? bigHistory(days: 30, vertices: 1_000) : []
            let history = MapStubHistory(levels: [3: levels])
            let zones = MapStubZones(emissions: [[Zone(id: UUID(), name: "Home", circle: zone)], []])
            let tiles = StubTiles(RouteTileRefresh(tilesAllowed: true, pending: pending))
            let model = MapModel(history: history, zones: zones, tiles: tiles)
            await model.load()
            #expect(model.drawsFromTiles == tilesOn)
            await history.setPurgedAreas([PurgedArea(circle: zone, deletedAt: Date(), confirmedAt: nil)])
            await model.followZones(untilApplied: 2)

            #expect(!model.clipCircles.contains(zone), "the zone is gone")
            let drawn = model.locallyDrawnDays(today: nil).filter { $0.date == day }
            var inner = zone
            inner.radiusMetres *= 0.9
            let inside = drawn.flatMap(\.lines).contains { line in
                zip(line.coordinates, line.coordinates.dropFirst()).contains {
                    CircleClip.crosses(from: $0, to: $1, circle: inner)
                }
            }
            #expect(!inside, "tiles \(tilesOn): the purged interior stays hidden in the pending layer")
            #expect(!drawn.isEmpty, "tiles \(tilesOn): the outside parts stay")
        }
    }
}
