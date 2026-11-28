import Foundation
import Testing
import TrackexCore
import TrackexUI
@testable import Trackex

/// DAYS-FAST: the Days tab shows its rows before the thumbnails' tracks, a saved copy before the hub's answer,
/// and an older hub's windows with one whole-range ask per load.
@MainActor
@Suite struct DaysLoadTests {
    private let d1 = LocalDay(year: 2026, month: 11, day: 23)!
    private let d2 = LocalDay(year: 2026, month: 11, day: 24)!
    private let d3 = LocalDay(year: 2026, month: 11, day: 25)!, today = LocalDay(year: 2026, month: 11, day: 25)!
    private let old = LocalDay(year: 2011, month: 5, day: 2)!

    private func summary(_ date: LocalDay) -> DaySummary {
        DaySummary(date: date, distanceMetres: 1000, durationSeconds: 600, maxSpeed: 2, pointCount: 10)
    }

    private func track(_ date: LocalDay) -> DayTrack {
        DayTrack(date: date, lines: [
            TrackLine(
                coordinates: [Coordinate(latitude: 10, longitude: 20), Coordinate(latitude: 10.009, longitude: 20)],
                source: .phone, meanSpeed: 2, visits: 1)
        ])
    }

    private func model(
        _ history: FakeDaysHistory, deletions: (any DeletionCoordinator)? = nil,
        log: (any DiagnosticsLog)? = nil
    ) -> DaysModel {
        DaysModel(history: history, zones: nil, deletions: deletions, isOffline: { false }, today: { today }, log: log)
    }

    /// Waits for `condition` for up to ten seconds of wall time.
    private func until(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(condition(), "timed out waiting for \(what)")
    }

    /// The rows show as soon as the index arrives; the tracks only add thumbnails later.
    @Test func theRowsShowWhileTheTracksAreStillOut() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1), summary(d2)]
        history.tracks = [track(d1)]
        history.holdNextLoad()
        let log = RecordingLog()
        let days = model(history, log: log)
        let load = Task { await days.load() }
        await until("the tracks read to park") { history.parked }
        await until("the rows to show while the tracks are out") { days.phase == .ready }
        #expect(days.days.map(\.date) == [d1, d2])
        #expect(days.tracks.isEmpty, "no thumbnail yet; the rows show without it")
        history.release()
        await load.value
        #expect(days.tracks[d1] != nil)
        let line = log.events.last { $0.fields["event"] == .string("days_load") }
        #expect(line?.kind == .session)
        #expect(line?.fields["rows"] == .int(2))
        #expect(line?.fields["index_from"] == .string("hub"))
        #expect(line?.fields["index_ms"] != nil && line?.fields["tracks_ms"] != nil)
    }

    /// A saved copy shows at once while the hub is asked, then the hub's answer replaces it; a day
    /// with a pending deletion stays out of the saved rows too.
    @Test func aSavedCopyShowsAtOnceAndIsRefreshedAfter() async {
        let history = FakeDaysHistory()
        history.saved = [summary(d1), summary(d2)]
        history.index = [summary(d1), summary(d3)]
        let deletions = FakeDeletions()
        deletions.pendingTargets = [.day(d2)]
        history.holdNextIndex()
        let days = model(history, deletions: deletions)
        let load = Task { await days.load() }
        await until("the index read to park") { history.parked }
        await until("the saved rows to show") { days.phase == .ready }
        #expect(days.days.map(\.date) == [d1])
        #expect(days.isSaved, "the Saved notice shows while the hub is asked")
        history.release()
        await load.value
        #expect(days.days.map(\.date) == [d1, d3])
        #expect(days.origin == .hub)
    }

    /// An older hub is read in windows, concurrently and in date order; the refusal is kept only within one
    /// load, so each later load asks for the whole range once again, and a hub updated meanwhile is read whole.
    @Test func anOlderHubIsAskedForTheWholeRangeOncePerLoad() async {
        let history = FakeDaysHistory()
        let future = LocalDay(year: 2030, month: 6, day: 1)!
        history.index = [summary(old), summary(d1), summary(future)]
        history.refuseLongRanges = true
        let log = RecordingLog()
        let days = model(history, log: log)
        await days.load()
        #expect(days.days.map(\.date) == [old, d1], "the windows end with the decade of next year")
        #expect(log.events.last?.fields["windows"] == .bool(true))
        let asked = history.windows.count
        await days.load()
        let second = history.windows.dropFirst(asked)
        #expect(second.filter { $0.1.year - $0.0.year > 10 }.count == 1, "one whole-range ask per load")
        history.refuseLongRanges = false
        await days.load()
        #expect(days.days.map(\.date) == [old, d1, future], "the updated hub is read whole")
        #expect(log.events.last?.fields["windows"] == .bool(false))
    }

    /// #178: an older hub's index saved before New Year still opens offline after it: the windows are fixed
    /// decades, and a copy saved by an earlier build under its shorter last window is still found.
    @Test func anOlderHubsSavedIndexOpensOfflineAfterNewYear() async {
        let before = LocalDay(year: 2026, month: 12, day: 31)!, after = LocalDay(year: 2027, month: 1, day: 2)!
        #expect(DaysModel.olderHubWindows(today: before).map(\.1) == DaysModel.olderHubWindows(today: after).map(\.1))
        // An earlier build's windows in 2026: the last one ended with 2027.
        let earlier = DayRangeWindows.windows(from: LocalDay(year: 1970, month: 1, day: 1)!, to: LocalDay(year: 2027, month: 12, day: 31)!)
        for saved in [DaysModel.olderHubWindows(today: before), earlier] {
            let history = FakeDaysHistory()
            history.saved = [summary(old), summary(d1)]
            history.savedRanges = saved
            history.daysFail = true
            let days = DaysModel(history: history, zones: nil, deletions: nil, isOffline: { true }, today: { after })
            await days.load()
            #expect(days.days.map(\.date) == [old, d1])
            #expect(days.isSaved)
        }
    }

    /// A failed index read leaves the saved rows, and the tracks that did arrive still give them thumbnails.
    @Test func aFailedIndexKeepsTheThumbnailsOfTheRowsShown() async {
        let history = FakeDaysHistory()
        history.saved = [summary(d1), summary(d2)]
        history.tracks = [track(d1), track(d3)]
        history.daysFail = true
        let days = model(history)
        await days.load()
        await days.thumbnailsSettled()
        #expect(days.days.map(\.date) == [d1, d2])
        #expect(days.isSaved)
        #expect(days.tracks.keys.sorted() == [d1], "only the rows shown")
        #expect(days.thumbnails[d1] != nil)
    }

    /// Tracks read before an area deletion lose its interior once it is known, even after its zone is gone:
    /// the area clips them by its deletion time, as on the map.
    @Test func tracksReadBeforeAnAreaPurgeNeverShowItsInterior() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1)]
        history.tracks = [track(d1)]
        let days = model(history)
        await days.load()
        await days.thumbnailsSettled()
        #expect(days.thumbnails[d1]?.count == 1)
        // Purged after the tracks were read, not yet confirmed; no zone or history circle covers it now.
        let circle = ZoneCircle(centre: Coordinate(latitude: 10.0045, longitude: 20), radiusMetres: 200)
        history.purged = [PurgedArea(circle: circle, deletedAt: Date(), confirmedAt: nil)]
        days.applyLocalDeletion(.area(circle))
        await days.thumbnailsSettled()
        let after = days.thumbnails[d1] ?? []
        #expect(after.count == 2, "the route is cut in two at the purged area")
        let set = ZoneSet(circles: [circle])
        #expect(after.flatMap(\.points).allSatisfy { (set.distanceToEdge($0) ?? 0) > -0.01 })
    }
}

/// Keeps every diagnostics line.
private final class RecordingLog: DiagnosticsLog, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [DiagnosticsEvent] = []
    var events: [DiagnosticsEvent] { lock.withLock { recorded } }
    func record(_ event: DiagnosticsEvent) { lock.withLock { recorded.append(event) } }
}
