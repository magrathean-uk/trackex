import Foundation
import Testing
import TrackexCore
import TrackexUI
@testable import Trackex

/// DAYS-FAST: the Days tab shows its rows before the thumbnails' tracks, a saved copy before the hub's answer,
/// and an older hub's windows without asking for the whole range again.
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
        indexRange: DaysIndexRange = DaysIndexRange(), log: (any DiagnosticsLog)? = nil
    ) -> DaysModel {
        DaysModel(
            history: history, zones: nil, deletions: deletions, isOffline: { false }, today: { today },
            indexRange: indexRange, log: log)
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
        history.release()
        await load.value
        #expect(days.days.map(\.date) == [d1, d3])
        #expect(days.origin == .hub)
    }

    /// Once the hub refused the whole range, later loads (this screen's and a new one's) go straight
    /// to the windows, which are read concurrently and kept in date order.
    @Test func aRefusedWholeRangeIsNotAskedForAgain() async {
        let history = FakeDaysHistory()
        history.index = [summary(old), summary(d1)]
        history.refuseLongRanges = true
        let range = DaysIndexRange()
        let days = model(history, indexRange: range)
        await days.load()
        #expect(days.days.map(\.date) == [old, d1])
        let asked = history.windows.count
        await days.load()
        await model(history, indexRange: range).load()
        let later = history.windows.dropFirst(asked)
        #expect(!later.isEmpty)
        #expect(later.allSatisfy { $0.1.year - $0.0.year <= 10 }, "the whole range was asked for again")
        #expect(days.days.map(\.date) == [old, d1])
    }
}

/// Keeps every diagnostics line.
private final class RecordingLog: DiagnosticsLog, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [DiagnosticsEvent] = []
    var events: [DiagnosticsEvent] { lock.withLock { recorded } }
    func record(_ event: DiagnosticsEvent) { lock.withLock { recorded.append(event) } }
}
