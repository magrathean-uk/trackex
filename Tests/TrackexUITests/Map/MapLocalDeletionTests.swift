import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexUI

/// Days deleted on the phone leave every local drawing and tap at once (loaded tracks and pending points),
/// compared in store order.
@MainActor
@Suite struct MapLocalDeletionTests {
    @Test func aDayDeletedOnThePhoneLeavesTheLocalDrawingBeforeTheReloadWaitsOnTheHub() async {
        let history = bigHistory(days: 30, vertices: 1_000)
        let deleted = history[5].date
        let stub = MapStubHistory(levels: [MapSimplification.coarsest: history])
        let tiles = StubTiles(RouteTileRefresh(tilesAllowed: true, pending: []))
        let model = MapModel(history: stub, zones: nil, tiles: tiles)
        await model.load()
        #expect(model.drawsFromTiles)

        // The day is deleted, unconfirmed: tiles go off and the slow tracks read still holds the day.
        await stub.deleteDay(deleted)
        tiles.deletionsAllow.withLock { $0 = false }
        await stub.holdNextTracks()
        let reload = Task { await model.reload() }
        let deadline = Date().addingTimeInterval(5)
        while await !stub.isHolding, Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(await stub.isHolding)
        #expect(!model.drawsFromTiles)
        let drawn = model.locallyDrawnDays(today: nil).map(\.date)
        #expect(!drawn.contains(deleted), "the loaded tracks read before the deletion do not draw it")
        #expect(drawn.count == 29)
        #expect(model.open(at: MapFixture.coordinate(500, 250), toleranceMetres: 20) == nil)
        await stub.release()
        await reload.value
    }

    /// #170: the day is deleted while a reload's read is already waiting on the hub; the history-change notice
    /// (`reloadIfStale(maxAge: 0)`) finds the map busy, yet the day leaves the drawing and taps at once, and the read
    /// that then finishes cannot bring it back.
    @Test func aDayDeletedWhileAReadIsInFlightLeavesAtOnceAndStaysGone() async {
        let history = bigHistory(days: 30, vertices: 1_000)
        let deleted = history[5].date
        let stub = MapStubHistory(levels: [MapSimplification.coarsest: history])
        let model = MapModel(history: stub, zones: nil, tiles: StubTiles(RouteTileRefresh(tilesAllowed: false, pending: [])))
        await model.load()
        #expect(model.open(at: MapFixture.coordinate(500, 250), toleranceMetres: 20) == deleted)
        model.openedDay = nil

        await stub.holdNextTracks()
        let reload = Task { await model.reload() }
        let deadline = Date().addingTimeInterval(5)
        while await !stub.isHolding, Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(await stub.isHolding)
        // The held read took its value before the deletion: it still holds the day.
        await stub.deleteDay(deleted)
        await model.reloadIfStale(maxAge: 0)
        #expect(!model.locallyDrawnDays(today: nil).map(\.date).contains(deleted))
        #expect(model.open(at: MapFixture.coordinate(500, 250), toleranceMetres: 20) == nil)

        await stub.release()
        await reload.value
        #expect(!model.locallyDrawnDays(today: nil).map(\.date).contains(deleted))
        #expect(model.locallyDrawnDays(today: nil).count == 29)
    }

    /// Review round 2, medium 12: a tombstone read taken before the deletion and answered after a newer one must not
    /// bring the day back while the hub read is still waiting.
    @Test func aLateTombstoneReadDoesNotUndoANewerDeletion() async {
        let history = bigHistory(days: 30, vertices: 1_000)
        let deleted = history[5].date
        let stub = MapStubHistory(levels: [MapSimplification.coarsest: history])
        let model = MapModel(history: stub, zones: nil, tiles: StubTiles(RouteTileRefresh(tilesAllowed: false, pending: [])))
        await model.load()

        await stub.holdDeletionsRead()
        await stub.holdNextTracks()
        let reload = Task { await model.reload() }
        let deadline = Date().addingTimeInterval(5)
        while await !stub.isHoldingDeletions, Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(await stub.isHoldingDeletions)
        await stub.deleteDay(deleted)
        await model.reloadIfStale(maxAge: 0)
        #expect(!model.locallyDrawnDays(today: nil).map(\.date).contains(deleted))

        // The older read now answers, without the day; the reload goes on to wait on the hub.
        await stub.releaseDeletions()
        while await !stub.isHolding, Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(await stub.isHolding)
        #expect(!model.locallyDrawnDays(today: nil).map(\.date).contains(deleted))
        #expect(model.open(at: MapFixture.coordinate(500, 250), toleranceMetres: 20) == nil)
        await stub.release()
        await reload.value
    }

    /// The review's pending case: the day has two fixes pending upload, read with the tiles' last refresh.
    /// After the deletion (unconfirmed, tracks stalled) the old pending line neither draws nor takes a tap.
    @Test func aDeletedDaysPendingPointsLeaveEveryDrawingAndTapBeforeTheNextRefresh() async {
        let history = bigHistory(days: 30, vertices: 1_000)
        let deleted = history[5].date
        let kept = history[6].date
        let pending = [
            DayTrack(date: deleted, lines: [MapFixture.line([(-500, 5000), (500, 5000)])]),
            DayTrack(date: kept, lines: [MapFixture.line([(-500, 6000), (500, 6000)])])
        ]
        let stub = MapStubHistory(levels: [MapSimplification.coarsest: history])
        let tiles = StubTiles(RouteTileRefresh(tilesAllowed: true, pending: pending))
        let model = MapModel(history: stub, zones: nil, tiles: tiles)
        await model.load()
        #expect(model.drawsFromTiles)
        #expect(model.open(at: MapFixture.coordinate(0, 5000), toleranceMetres: 20) == deleted)
        model.openedDay = nil

        await stub.deleteDay(deleted)
        tiles.deletionsAllow.withLock { $0 = false }
        await stub.holdNextTracks()
        let reload = Task { await model.reload() }
        let deadline = Date().addingTimeInterval(5)
        while await !stub.isHolding, Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(await stub.isHolding)
        #expect(!model.drawsFromTiles)
        #expect(model.visiblePending.map(\.date) == [kept])
        #expect(!model.locallyDrawnDays(today: nil).map(\.date).contains(deleted))
        #expect(model.open(at: MapFixture.coordinate(0, 5000), toleranceMetres: 20) == nil)
        #expect(model.open(at: MapFixture.coordinate(0, 6000), toleranceMetres: 20) == kept)
        await stub.release()
        await reload.value
    }

    /// Pending points read after the deletion (a day recorded again) still draw: the filter is by store order.
    @Test func pendingPointsReadAfterTheDeletionStillDraw() async {
        let history = bigHistory(days: 3, vertices: 10)
        let day = history[1].date
        let stub = MapStubHistory(levels: [MapSimplification.coarsest: history])
        await stub.deleteDay(day)
        let again = DayTrack(date: day, lines: [MapFixture.line([(-500, 5000), (500, 5000)])])
        let tiles = StubTiles(RouteTileRefresh(tilesAllowed: false, pending: [again], deletionSequence: 1))
        let model = MapModel(history: stub, zones: nil, tiles: tiles)
        await model.load()
        #expect(model.visiblePending.map(\.date) == [day])
        #expect(model.open(at: MapFixture.coordinate(0, 5000), toleranceMetres: 20) == day)
    }
}
