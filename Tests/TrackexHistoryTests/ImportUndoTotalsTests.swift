import Foundation
import Testing
import TrackexCore
import TrackexImport
import TrackexStore
@testable import TrackexHistory

/// An import undone while the hub is out of reach also leaves the map's lines and the day totals. Synthetic
/// coordinates only.
@Suite struct ImportUndoTotalsTests {
    private let day3 = LocalDay("2026-03-03")!

    private func line(_ source: PointSource) -> TrackLine {
        TrackLine(coordinates: [coordinate(north: 0), coordinate(north: 600)], source: source, meanSpeed: 1, visits: 1)
    }

    @Test func undoneLinesAndTotalsAreHeldBackUntilTheHubConfirms() async throws {
        let rig = try Rig()
        let imported = walk(on: day2).map { point in
            var point = point
            point.source = .gpx
            return point
        }
        // Day 3 is in reach of the import's instants at another UTC offset, but the file covers day 2 alone.
        let days = [DayTrack(date: day2, lines: [line(.phone), line(.gpx)]), DayTrack(date: day3, lines: [line(.gpx)])]
        await rig.hub.setTracks(.all, level: 3, [.init(nil, days, nil, "t-1")])
        await rig.hub.setDays([.init(nil, [summary(day2), summary(day3)], nil, "d-1")])
        #expect(try await rig.history.tracks(period: .all, level: 3).value.days == days)
        #expect(try await rig.history.days(from: day1, to: day10).value.allSatisfy { !$0.figuresPending })

        await rig.hub.setFailure(.unreachable)
        rig.clock.set(noon(day2) + 3_600)
        _ = try await rig.store.pointSink.importing(.gpx, title: "walk.gpx")
            .commit(imported, origin: .gpx(routeID: "walk#0"), endOfStream: true)
        let run = try #require(try await rig.store.importRuns().first)
        try await rig.store.undoImport(run.id)

        for history in [rig.history, rig.relaunched()] {
            let tracks = try await history.tracks(period: .all, level: 3)
            #expect(tracks.origin == .cache)
            #expect(tracks.value.days == [DayTrack(date: day2, lines: [line(.phone)]), days[1]])
            #expect(try await history.days(from: day1, to: day10).value.map(\.figuresPending) == [true, false])
        }

        // Confirmed, and the hub kept the points for another import, so its reply and tag are what they were: a read
        // asked for since shows them again.
        let operation = try #require(try await rig.store.operations().first)
        try await rig.store.markInFlight(operation.id)
        try await rig.store.acknowledgeDelete(operation.id, hubDeleted: 0, hubKept: imported.count)
        await rig.hub.setFailure(nil)
        rig.clock.advance(60)
        #expect(try await rig.history.tracks(period: .all, level: 3).value.days == days)
        #expect(try await rig.history.days(from: day1, to: day10).value.allSatisfy { !$0.figuresPending })
    }
}
