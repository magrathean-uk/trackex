import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// An inferred `arrived` marker takes the device zone's offset at its own time (#187).
@Suite struct InferredOffsetTests {
    enum Path: CaseIterable { case fixThenStationary, stationaryThenFix, visit }

    struct Change: Sendable {
        var zone: String
        /// The instant the clocks change.
        var instant: TimeInterval
        var before: Int
        var after: Int
    }

    static let changes = [
        // Midnight goes back to 23:00 on 4 April 2026.
        Change(zone: "America/Santiago", instant: 1_775_358_000, before: -180, after: -240),
        // Midnight goes forward to 01:00 on 6 September 2026.
        Change(zone: "America/Santiago", instant: 1_788_667_200, before: -240, after: -180),
        // The hour from 01:00 repeats on 25 October 2026.
        Change(zone: "Europe/London", instant: 1_792_890_000, before: 60, after: 0)
    ]

    private func sample(_ time: TimeInterval, offset: Int, north: Double = 0) -> LocationSample {
        var sample = Fix.sample(at: 0, north: north)
        sample.timestamp = Date(timeIntervalSince1970: time)
        sample.utcOffsetMinutes = offset
        return sample
    }

    private func arrive(
        _ path: Path, fix: LocationSample, at time: TimeInterval, zone: String
    ) throws -> (marker: Point, pipeline: TrackingPipeline) {
        var pipeline = TrackingPipeline()
        pipeline.deviceTimeZone = try #require(TimeZone(identifier: zone))
        let now = Date(timeIntervalSince1970: time)
        let events: [LocationEvent] = switch path {
        case .fixThenStationary: [.sample(fix), .stationary(true)]
        case .stationaryThenFix: [.stationary(true), .sample(fix)]
        case .visit: [.visit(.arrived, fix)]
        }
        let points = events.flatMap { pipeline.handle($0, now: now).points }
        return (try #require(points.first { $0.event == .arrived }), pipeline)
    }

    /// A visit's marker carries the visit's own time, so it stays on the fix's side of the change.
    @Test(arguments: InferredOffsetTests.changes, Path.allCases)
    func theArrivalOffsetMatchesTheMarkerTime(change: Change, path: Path) throws {
        let fix = sample(change.instant - 60, offset: change.before)
        let (marker, pipeline) = try arrive(path, fix: fix, at: change.instant + 30, zone: change.zone)
        let expected = path == .visit ? change.before : change.after
        #expect(marker.utcOffsetMinutes == expected)
        #expect(pipeline.stay?.utcOffsetMinutes == expected)
        let replayed = try arrive(path, fix: fix, at: change.instant + 30, zone: change.zone).marker
        #expect(marker == replayed)
    }

    @Test(arguments: [Path.fixThenStationary, .stationaryThenFix])
    func anArrivalAcrossTheMidnightReversalStaysOnTheEarlierDay(path: Path) throws {
        let change = Self.changes[0]
        let fix = sample(change.instant - 60, offset: change.before)
        let marker = try arrive(path, fix: fix, at: change.instant + 30, zone: change.zone).marker
        #expect(marker.day == LocalDay(year: 2026, month: 4, day: 4))
    }

    /// Travel, or an offset a visit reports that the device zone does not explain.
    @Test(arguments: Path.allCases)
    func anOffsetTheDeviceZoneDoesNotExplainIsKept(path: Path) throws {
        let change = Self.changes[0]
        let fix = sample(change.instant - 60, offset: 540)
        let marker = try arrive(path, fix: fix, at: change.instant + 30, zone: change.zone).marker
        #expect(marker.utcOffsetMinutes == 540)
    }

    @Test func theDepartureAfterACorrectedArrivalFollowsTheDeviceZone() throws {
        let change = Self.changes[0]
        var (_, pipeline) = try arrive(
            .fixThenStationary, fix: sample(change.instant - 60, offset: change.before), at: change.instant + 30,
            zone: change.zone)
        _ = pipeline.handle(.stationary(false), now: Date(timeIntervalSince1970: change.instant + 100))
        let out = sample(change.instant + 200, offset: change.after, north: 500)
        let points = pipeline.handle(.sample(out), now: out.timestamp).points
        #expect(points.first?.event == .left)
        #expect(points.first?.utcOffsetMinutes == change.after)
    }
}
