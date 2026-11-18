import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

private let dates = ["2025-06-01", "2026-03-04", "2026-11-12", "2026-11-13"]

@MainActor
@Suite("Map model")
struct MapModelTests {
    private func loadedModel(
        levels: [Int: [DayTrack]] = [3: MapFixture.days(dates)], circles: [ZoneCircle] = [], zones: (any ZoneStoring)? = nil
    ) async -> (MapModel, MapStubHistory) {
        let history = MapStubHistory(levels: levels, circles: circles)
        let model = MapModel(history: history, zones: zones)
        await model.load()
        return (model, history)
    }

    @Test("Loading reads every day once at the coarsest level and anchors on the latest day")
    func loadReadsAllTime() async {
        let (model, history) = await loadedModel()
        let calls = await history.trackCalls
        #expect(calls.count == 1)
        #expect(calls.first?.period == .all)
        #expect(calls.first?.level == MapSimplification.coarsest)
        #expect(model.phase == .ready)
        #expect(model.displayedLevel == 3)
        #expect(model.visibleDays.map(\.date.description) == dates)
        #expect(model.filter.anchor == MapFixture.day("2026-11-13"))
    }

    @Test("Period filter and speed switch redraw from the cache without a history call")
    func filterAndSpeedNeedNoRequest() async {
        let (model, history) = await loadedModel()
        let before = await history.callCount
        let revision = model.contentRevision

        model.selectPeriod(.year)
        #expect(model.visibleDays.map(\.date.description) == ["2026-03-04", "2026-11-12", "2026-11-13"])
        model.selectPeriod(.month)
        #expect(model.visibleDays.map(\.date.description) == ["2026-11-12", "2026-11-13"])
        model.selectPeriod(.day)
        #expect(model.visibleDays.map(\.date.description) == ["2026-11-13"])
        model.colourBySpeed = true
        model.selectPeriod(.allTime)
        #expect(model.visibleDays.count == dates.count)

        // Let any work the switches might have started run before counting.
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await history.callCount == before)
        #expect(model.contentRevision > revision)
    }

    @Test("Stepping moves to the nearest period with data and stops at the ends")
    func stepping() async {
        let (model, _) = await loadedModel()
        model.selectPeriod(.year)
        #expect(model.canStepBack)
        #expect(!model.canStepForward)
        model.step(-1)
        #expect(model.visibleDays.map(\.date.description) == ["2025-06-01"])
        #expect(!model.canStepBack)
        model.step(-1)
        #expect(model.filter.anchor == MapFixture.day("2025-06-01"))
        model.step(1)
        #expect(model.filter.anchor == MapFixture.day("2026-03-04"))

        model.selectPeriod(.day)
        model.step(1)
        #expect(model.visibleDays.map(\.date.description) == ["2026-11-12"])
    }

    @Test("The level follows the zoom and each level is fetched once")
    func levelFollowsZoom() async {
        let fine = MapFixture.days(["2026-11-13"])
        let (model, history) = await loadedModel(levels: [3: MapFixture.days(dates), 0: fine])

        await model.zoomChanged(metresPerPoint: 1)
        #expect(model.requestedLevel == 0)
        #expect(model.displayedLevel == 0)
        #expect(model.allDays == fine)

        await model.zoomChanged(metresPerPoint: 500)
        #expect(model.displayedLevel == 3)
        await model.zoomChanged(metresPerPoint: 1)
        await model.zoomChanged(metresPerPoint: 1.5)

        let levels = await history.trackCalls.map(\.level)
        #expect(levels == [3, 0])
    }

    @Test("A level that fails to load keeps the drawn level on screen")
    func failedLevelKeepsCurrent() async {
        let (model, history) = await loadedModel()
        await history.setFailing(true)
        await model.zoomChanged(metresPerPoint: 1)
        #expect(model.requestedLevel == 0)
        #expect(model.displayedLevel == 3)
        #expect(model.phase == .ready)
        #expect(model.visibleDays.count == dates.count)
    }

    @Test("Cached history is marked stale")
    func staleCache() async {
        let history = MapStubHistory(levels: [3: MapFixture.days(dates)])
        await history.setOrigin(.cache)
        let model = MapModel(history: history, zones: nil)
        await model.load()
        #expect(model.isStale)
        #expect(model.visibleDays.count == dates.count)

        await history.setOrigin(.hub)
        await model.reload()
        #expect(!model.isStale)
    }

    @Test("No history and no cache fails, and a retry recovers")
    func failureAndRetry() async {
        let history = MapStubHistory(levels: [3: MapFixture.days(dates)])
        await history.setFailing(true)
        let model = MapModel(history: history, zones: nil)
        await model.load()
        guard case .failed = model.phase else {
            Issue.record("expected failed, got \(model.phase)")
            return
        }
        await history.setFailing(false)
        await model.reload()
        #expect(model.phase == .ready)
        #expect(model.visibleDays.count == dates.count)
    }

    @Test("Coming back reads the history again, so a deleted day is gone")
    func reloadDropsDeletedDay() async {
        let (model, history) = await loadedModel()
        await history.setDays(MapFixture.days(Array(dates.dropLast())), level: 3)
        await model.reload()
        #expect(!model.allDays.contains { $0.date == MapFixture.day("2026-11-13") })
        #expect(await history.trackCalls.count == 2)
    }

    @Test("Clip circles are the phone's zones and the history clip circles, each once")
    func clipCirclesMergeZonesAndHistory() async {
        let zone = ZoneCircle(centre: MapFixture.coordinate(0, 0), radiusMetres: 200)
        let area = ZoneCircle(centre: MapFixture.coordinate(800, 0), radiusMetres: 100)
        let moved = ZoneCircle(centre: MapFixture.coordinate(-800, 0), radiusMetres: 150)
        let zones = MapStubZones(emissions: [
            [Zone(id: UUID(), name: "Home", circle: zone)],
            [Zone(id: UUID(), name: "Home", circle: zone), Zone(id: UUID(), name: "Work", circle: moved)]
        ])
        let (model, history) = await loadedModel(circles: [zone, area], zones: zones)
        await model.followZones()
        #expect(model.clipCircles == [zone, moved, area])
        // Each zone change reads the history clip circles again (load, then two emissions).
        #expect(await history.clipCalls == 3)
    }

    @Test("A tap opens the nearest visible day; inside a zone or off every line it opens nothing")
    func tapOpensDay() async {
        let zone = ZoneCircle(centre: MapFixture.coordinate(0, 1000), radiusMetres: 200)
        let (model, _) = await loadedModel(circles: [zone])

        #expect(model.open(at: MapFixture.coordinate(300, 1020), toleranceMetres: 50) == MapFixture.day("2026-11-12"))
        #expect(model.openedDay == MapFixture.day("2026-11-12"))

        model.openedDay = nil
        #expect(model.open(at: MapFixture.coordinate(0, 1000), toleranceMetres: 50) == nil)
        #expect(model.open(at: MapFixture.coordinate(0, 250), toleranceMetres: 50) == nil)
        #expect(model.openedDay == nil)

        model.selectPeriod(.day)
        #expect(model.open(at: MapFixture.coordinate(300, 1020), toleranceMetres: 50) == nil)
        #expect(model.open(at: MapFixture.coordinate(300, 1490), toleranceMetres: 50) == MapFixture.day("2026-11-13"))
    }

    @Test("A foreground reload waits for a minute unless the saved copy is showing or the last read failed")
    func reloadIfStale() async {
        let clock = MapTestClock()
        let history = MapStubHistory(levels: [3: MapFixture.days(dates)])
        let model = MapModel(history: history, zones: nil, now: { clock.now })
        #expect(model.lastFetchedAt == nil)
        await model.load()
        #expect(model.lastFetchedAt == clock.now)
        #expect(await history.trackCalls.count == 1)

        clock.advance(30)
        await model.reloadIfStale()
        #expect(await history.trackCalls.count == 1)

        clock.advance(31)
        await model.reloadIfStale()
        #expect(await history.trackCalls.count == 2)
        #expect(model.lastFetchedAt == clock.now)

        // After an upload the throttle is skipped.
        await model.reloadIfStale(maxAge: 0)
        #expect(await history.trackCalls.count == 3)

        // A day that is open reloads when it closes, so nothing happens meanwhile.
        model.openedDay = MapFixture.day("2026-11-13")
        clock.advance(120)
        await model.reloadIfStale()
        #expect(await history.trackCalls.count == 3)
        model.openedDay = nil

        // While the saved copy shows, every foreground tries the hub again.
        await history.setOrigin(.cache)
        clock.advance(120)
        await model.reloadIfStale()
        #expect(model.isStale)
        await history.setOrigin(.hub)
        await model.reloadIfStale()
        #expect(!model.isStale)
    }

    @Test("An upload that lands while a read is in flight queues one more read, so its points still show")
    func uploadDuringReadQueuesRefresh() async {
        let clock = MapTestClock()
        let history = MapStubHistory(levels: [3: MapFixture.days(dates)])
        let model = MapModel(history: history, zones: nil, now: { clock.now })
        await model.load()
        clock.advance(120)

        await history.holdNextTracks()
        let foreground = Task { await model.reloadIfStale() }
        while await !history.isHolding { await Task.yield() }
        // The read in flight started before the upload; the upload's ack asks for a refresh meanwhile.
        await history.setDays(MapFixture.days(dates + ["2026-11-14"]), level: 3)
        await model.reloadIfStale(maxAge: 0)
        // A plain foreground check during the read adds nothing.
        await model.reloadIfStale()
        #expect(await history.trackCalls.count == 2)

        await history.release()
        await foreground.value
        #expect(await history.trackCalls.count == 3)
        #expect(model.allDays.map(\.date.description).contains("2026-11-14"))
    }

    @Test("A read served from the saved copy does not start the minute's throttle, and an unchanged read does not redraw")
    func savedCopyIsNotFresh() async {
        let clock = MapTestClock()
        let history = MapStubHistory(levels: [3: MapFixture.days(dates)])
        let model = MapModel(history: history, zones: nil, now: { clock.now })
        await model.load()
        let fetched = model.lastFetchedAt
        let revision = model.contentRevision

        // Same days again: nothing changed on screen.
        clock.advance(120)
        await model.reload()
        #expect(model.lastFetchedAt == clock.now)
        #expect(model.contentRevision == revision)

        // The hub was too slow and the saved copy answered: not counted as fresh.
        clock.advance(120)
        await history.setOrigin(.cache)
        await model.reload()
        #expect(model.isStale)
        #expect(model.lastFetchedAt != clock.now)
        #expect(model.lastFetchedAt != fetched)

        // Changed days do redraw.
        await history.setOrigin(.hub)
        await history.setDays(MapFixture.days(dates + ["2026-11-14"]), level: 3)
        await model.reload()
        #expect(!model.isStale)
        #expect(model.contentRevision > revision)
    }

    @Test("A failed first read is not counted as fetched, and the next foreground retries it")
    func failedReadRetries() async {
        let history = MapStubHistory(levels: [3: MapFixture.days(dates)])
        await history.setFailing(true)
        let model = MapModel(history: history, zones: nil)
        await model.load()
        #expect(model.lastFetchedAt == nil)
        await history.setFailing(false)
        await model.reloadIfStale()
        #expect(model.phase == .ready)
        #expect(model.lastFetchedAt != nil)
    }

    @Test("Only a change of the period filter asks the map to bring the routes into view")
    func fitRequestFollowsFilter() async {
        let (model, _) = await loadedModel()
        let first = model.fitRequest
        model.colourBySpeed = true
        #expect(model.fitRequest == first)
        model.selectPeriod(.month)
        #expect(model.fitRequest > first)
        let second = model.fitRequest
        model.step(-1)
        #expect(model.fitRequest > second)
        let third = model.fitRequest
        model.selectPeriod(.month)
        #expect(model.fitRequest == third)
    }
}

/// A clock the tests move by hand.
final class MapTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)

    var now: Date { lock.withLock { current } }

    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}
