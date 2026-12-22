import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexUI

/// #295: the all-time map draws, taps and frames only under confirmed exclusion rules. Synthetic tracks only.
@MainActor
@Suite("Map rules hold")
struct MapRulesHoldTests {
    private let zone = ZoneCircle(centre: MapFixture.coordinate(0, 0), radiusMetres: 100)
    private let day = MapFixture.day("2026-05-01")
    private let never: @Sendable (Duration) async throws -> Void = { _ in throw CancellationError() }

    private func history(circles: [ZoneCircle] = []) -> MapStubHistory {
        MapStubHistory(levels: [3: [DayTrack(date: day, lines: [MapFixture.line([(-1000, 0), (1000, 0)])])]], circles: circles)
    }

    private func drawsInside(_ model: MapModel, _ circle: ZoneCircle) -> Bool {
        var inner = circle
        inner.radiusMetres *= 0.9
        return model.allDays.flatMap(\.lines).contains { line in
            CircleClip.outside(line.coordinates, circles: model.clipCircles).contains { piece in
                zip(piece, piece.dropFirst()).contains { CircleClip.crosses(from: $0, to: $1, circle: inner) }
            }
        }
    }

    @Test("An unreadable rule store is not an empty rule set: nothing is drawn or tapped, then the confirmed empty set draws")
    func coldStartUnreadableIsNotEmpty() async {
        let unreadable = history()
        await unreadable.setRulesFailing(true)
        let held = MapModel(history: unreadable, zones: nil, sleep: never)
        await held.load()
        #expect(held.rules == .unavailable && !held.rulesConfirmed)
        #expect(held.allDays.isEmpty && held.visiblePending.isEmpty && held.locallyDrawnDays(today: nil).isEmpty)
        #expect(held.open(at: MapFixture.coordinate(0, 5), toleranceMetres: 50) == nil)

        let empty = MapModel(history: history(), zones: nil, sleep: never)
        await empty.load()
        #expect(empty.rules == .confirmed && empty.clipCircles.isEmpty)
        #expect(!empty.allDays.isEmpty)
        #expect(empty.open(at: MapFixture.coordinate(0, 5), toleranceMetres: 50) == day)
    }

    @Test("No saved, pending or tile layer bypasses the hold")
    func noLayerBypassesTheHold() async {
        for tilesOn in [false, true] {
            let stub = MapStubHistory(levels: [3: tilesOn ? bigHistory(days: 30, vertices: 1_000) : []])
            let pending = [DayTrack(date: day, lines: [MapFixture.line([(-1000, 0), (1000, 0)])])]
            let tiles = StubTiles(RouteTileRefresh(tilesAllowed: true, pending: pending))
            let model = MapModel(history: stub, zones: nil, sleep: never, tiles: tiles)
            await model.load()
            #expect(model.drawsFromTiles == tilesOn)
            #expect(!model.locallyDrawnDays(today: day).isEmpty, "tiles \(tilesOn): pending shows under confirmed rules")
            await stub.setRulesFailing(true)
            await stub.setCacheCause(.unreachable)
            await stub.setOrigin(.cache)
            await model.reload()
            #expect(model.rules == .unavailable)
            #expect(model.allDays.isEmpty && model.visiblePending.isEmpty, "tiles \(tilesOn)")
            #expect(model.displayedDays(on: day).isEmpty && model.locallyDrawnDays(today: day).isEmpty)
            #expect(model.open(at: MapFixture.coordinate(0, 5), toleranceMetres: 50) == nil)
            #expect(model.openedDay == nil)
        }
    }

    @Test("A saved copy (offline) draws once the rules are confirmed")
    func offlineRoutesSurvive() async {
        let stub = history()
        await stub.setOrigin(.cache)
        await stub.setCacheCause(.unreachable)
        let model = MapModel(history: stub, zones: nil, sleep: never)
        await model.load()
        #expect(model.isStale && model.rulesConfirmed && !model.allDays.isEmpty)
    }

    @Test("A failed later read hides the routes; recovery draws under the latest rules")
    func recoveryUsesTheLatestRules() async {
        let stub = history()
        let model = MapModel(history: stub, zones: nil, sleep: never)
        await model.load()
        #expect(drawsInside(model, zone), "no rule yet: the line passes through the place")

        await stub.setRulesFailing(true)
        await model.reload()
        #expect(model.rules == .unavailable && model.allDays.isEmpty)

        await stub.setCircles([zone])
        await stub.setRulesFailing(false)
        await model.reload()
        #expect(model.rulesConfirmed && model.clipCircles == [zone])
        #expect(!model.allDays.isEmpty)
        #expect(!drawsInside(model, zone), "no line bridges the excluded interval")
    }

    @Test("A rule change during a fetch is read again before anything is published")
    func ruleChangeDuringFetch() async {
        let stub = history()
        await stub.setRulesRevision(1)
        let model = MapModel(history: stub, zones: nil, sleep: never)
        await stub.holdNextTracks()
        let loading = Task { await model.load() }
        #expect(await stub.waitUntilHolding(), "the tracks read was held")
        // A zone is added while the tracks are being read.
        await stub.setCircles([zone])
        await stub.setRulesRevision(2)
        await stub.release()
        await loading.value
        #expect(model.rulesConfirmed && model.clipCircles == [zone])
        #expect(!drawsInside(model, zone), "the superseded drawing was never the one left on screen")
    }

    @Test("A rule change that cannot be read leaves nothing drawn")
    func supersededThenUnreadable() async {
        let stub = history()
        await stub.setRulesRevision(1)
        let model = MapModel(history: stub, zones: nil, sleep: never)
        await stub.holdNextTracks()
        let loading = Task { await model.load() }
        #expect(await stub.waitUntilHolding(), "the tracks read was held")
        await stub.setRulesRevision(2)
        await stub.setRulesFailing(true)
        await stub.release()
        await loading.value
        #expect(model.rules == .unavailable)
        #expect(model.allDays.isEmpty && model.open(at: MapFixture.coordinate(0, 5), toleranceMetres: 50) == nil)
    }

    @Test("A terminated zone stream holds the routes, then observation is re-established with the latest rules")
    func terminatedStreamRecovers() async {
        let stub = history()
        let zones = MapStubZones(plans: [
            .init(emissions: [], finishes: true),
            .init(emissions: [[Zone(id: UUID(), name: "Home", circle: zone)]], finishes: false)
        ])
        let seen = Mutex<[MapModel.RulesState]>([])
        let box = ModelBox()
        let model = MapModel(history: stub, zones: zones, sleep: { _ in
            let state = await MainActor.run { box.model?.rules }
            if let state { seen.withLock { $0.append(state) } }
            // The store becomes readable again while followZones waits, with a zone that arrived meanwhile.
            await stub.setCircles([zone])
        })
        box.model = model
        await model.load()
        #expect(model.rulesConfirmed)
        await model.followZones(untilApplied: 1)
        #expect(seen.withLock { $0 } == [.unavailable], "held while the stream was down")
        #expect(zones.subscriptions == 2)
        #expect(model.rulesConfirmed && model.clipCircles == [zone])
        #expect(!drawsInside(model, zone))
    }
}

@MainActor
private final class ModelBox { var model: MapModel? }
