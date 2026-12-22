import Foundation
import Testing
import TrackexCore
@testable import TrackexImport

/// An export with nothing the rules let through is not a failure to write (#303).
@MainActor @Suite struct GPXExportFailureTests {
    private let day = LocalDay(year: 2026, month: 3, day: 14)!

    @Test func noEligibleGeometryIsNotAFailureToMakeTheFile() async {
        let job = GPXExportJob(maker: { _, _, _, _ in nil })
        job.start(day: day, points: [], clipCircles: [], allowed: { true })
        await job.finished()
        #expect(job.file == nil && !job.busy)
        #expect(job.failure == .noEligibleGeometry)
        job.failed = false
        #expect(job.failure == nil)
    }

    @Test func aRulesReadFailureOrWriteFailureIsAFailure() async {
        let job = GPXExportJob(maker: { _, _, _, _ in Data("x".utf8) }, writer: { _, _ in nil })
        job.start(day: day, points: [], clipCircles: [], allowed: { true })
        await job.finished()
        #expect(job.failure == .couldNotMake)

        struct Unreadable: Error {}
        let other = GPXExportJob(maker: { _, _, _, _ in Data("x".utf8) })
        other.start(day: day, points: [], rules: { throw Unreadable() }, revisionNow: { nil }, allowed: { true })
        await other.finished()
        #expect(other.failure == .couldNotMake)
    }

    @Test func aNewStartClearsTheOldFailureAndASecondStartWhileBusyIsIgnored() async {
        let job = GPXExportJob(maker: { _, _, _, _ in nil })
        job.start(day: day, points: [], clipCircles: [], allowed: { true })
        await job.finished()
        #expect(job.failure != nil)
        job.start(day: day, points: [], clipCircles: [], allowed: { true })
        #expect(job.failure == nil && job.busy)
        job.start(day: day, points: [], clipCircles: [], allowed: { true })   // ignored while busy
        await job.finished()
        #expect(job.failure == .noEligibleGeometry)
    }
}
