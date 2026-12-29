import Foundation
import Testing
import TrackexCore
@testable import TrackexImport

/// A maker that records the circles it was given and parks until released; its bytes name the call.
private actor Maker {
    private(set) var circles: [[ZoneCircle]] = []
    private var gate: CheckedContinuation<Void, Never>?
    private var entered: CheckedContinuation<Void, Never>?
    private let empty: Bool

    /// With `empty`, every call finds nothing to write.
    init(empty: Bool = false) { self.empty = empty }

    func make(_ clip: [ZoneCircle]) async -> Data? {
        circles.append(clip)
        let call = circles.count
        await withCheckedContinuation { continuation in
            gate = continuation
            entered?.resume()
            entered = nil
        }
        return empty ? nil : Data("call \(call)".utf8)
    }

    /// Returns once call `n` is parked.
    func waitForCall(_ n: Int) async {
        if circles.count >= n, gate != nil { return }
        await withCheckedContinuation { entered = $0 }
    }

    func release() { gate?.resume(); gate = nil }
}

/// A maker that never waits: `result` runs for each call, may change the rules meanwhile, and gives nil when there is
/// nothing to export.
@MainActor private final class ScriptedMaker {
    private(set) var circles: [[ZoneCircle]] = []
    var result: (_ call: Int) -> Data? = { _ in nil }

    func make(_ clip: [ZoneCircle]) -> Data? {
        circles.append(clip)
        return result(circles.count)
    }
}

/// The store as the export sees it: the rules a read returns, and the revision read at publication.
@MainActor private final class Store {
    var rules = GPXExportRules(clipCircles: [], revision: 1)
    var revision: Int64 = 1
    var writes = 0
    var exportAllowed = true
    var exportBlocked = false
    var reads = 0
    /// Runs inside each rules read, after it is counted.
    var duringRead: (_ read: Int) -> Void = { _ in }

    func read() -> GPXExportRules {
        reads += 1
        duringRead(reads)
        return rules
    }

    /// A deletion allows no export, and no reload will.
    func delete() {
        exportAllowed = false
        exportBlocked = true
    }

    func save(_ circles: [ZoneCircle]) {
        revision += 1
        rules = GPXExportRules(clipCircles: circles, revision: revision)
    }
}

/// GPX export cuts the bytes in memory and publishes them only under the revision they were cut by (round 3
/// blocker 5); a revision announced after publication closes the share.
@MainActor @Suite struct GPXExportRulesTests {
    private let day = LocalDay(year: 2026, month: 3, day: 14)!
    private let zone = ZoneCircle(centre: Coordinate(latitude: 10, longitude: -30), radiusMetres: 100)

    private func job(_ maker: Maker, _ store: Store) -> GPXExportJob {
        GPXExportJob(
            maker: { _, _, circles, _ in await maker.make(circles) },
            writer: { data, day in
                store.writes += 1
                return GPXTempFile.write(data, day: day)
            })
    }

    private func job(_ maker: ScriptedMaker, _ store: Store) -> GPXExportJob {
        GPXExportJob(
            maker: { _, _, circles, _ in await maker.make(circles) },
            writer: { data, day in
                store.writes += 1
                return GPXTempFile.write(data, day: day)
            })
    }

    private func start(_ job: GPXExportJob, _ store: Store) {
        job.start(
            day: day, points: [], rules: { await store.read() }, revisionNow: { store.revision },
            allowed: { store.exportAllowed }, blocked: { store.exportBlocked })
    }

    private func contents(_ file: GPXTempFile?) throws -> String {
        let url = try #require(file).url
        let data = try Data(contentsOf: url)
        return try #require(String(bytes: data, encoding: .utf8))
    }

    @Test func aZoneCommittedAfterTheLastReadIsNeverPublishedUnder() async throws {
        let maker = Maker()
        let store = Store()
        let job = job(maker, store)
        start(job, store)

        await maker.waitForCall(1)
        // The export read revision 1; revision 2 lands before it publishes.
        store.save([zone])
        await maker.release()
        await maker.waitForCall(2)
        #expect(job.file == nil)
        #expect(store.writes == 0)
        #expect(await maker.circles == [[], [zone]])

        await maker.release()
        await job.finished()
        #expect(try contents(job.file) == "call 2")
        #expect(store.writes == 1)
        job.close()
    }

    @Test func rulesThatKeepChangingNeverReachTheShareSheet() async throws {
        let maker = Maker()
        let store = Store()
        let job = job(maker, store)
        start(job, store)
        for call in 1...GPXExportJob.maxAttempts {
            await maker.waitForCall(call)
            store.save(Array(repeating: zone, count: call))
            await maker.release()
        }
        await job.finished()
        #expect(job.file == nil && job.failed)
        #expect(store.writes == 0)
    }

    @Test func rulesChangedDuringAnEmptyResultAreReadAgainBeforeItIsReported() async throws {
        let maker = ScriptedMaker()
        let store = Store()
        store.save([zone])
        maker.result = { call in
            guard call == 1 else { return Data("call \(call)".utf8) }
            // The zone that leaves nothing to export is deleted before the empty result arrives.
            store.save([])
            return nil
        }
        let job = job(maker, store)
        start(job, store)
        await job.finished()
        #expect(maker.circles == [[zone], []])
        #expect(try contents(job.file) == "call 2")
        #expect(store.writes == 1 && !job.failed && !job.busy)
        job.close()
    }

    @Test func anEmptyResultUnderTheCurrentRulesIsReportedWithoutAnotherTry() async {
        let maker = ScriptedMaker()
        let store = Store()
        let job = job(maker, store)
        start(job, store)
        await job.finished()
        #expect(maker.circles.count == 1)
        #expect(job.failure == .noEligibleGeometry && store.writes == 0)
    }

    @Test func emptyResultsUnderRulesThatKeepChangingStopAtTheLimit() async {
        let maker = ScriptedMaker()
        let store = Store()
        maker.result = { call in
            store.save(Array(repeating: zone, count: call))
            return nil
        }
        let job = job(maker, store)
        start(job, store)
        await job.finished()
        #expect(maker.circles.count == GPXExportJob.maxAttempts)
        // No result was made under the rules in force, so none says that there is nothing to export.
        #expect(job.file == nil && job.failure == .couldNotMake && store.writes == 0)
    }

    /// A zone change makes the screen load the day again, and it allows no export until that ends. The export must
    /// outlast the reload, whether or not the first result had content.
    @Test(arguments: [nil, Data("old rules".utf8)])
    func aReloadUnderNewRulesDoesNotEndTheExport(first: Data?) async throws {
        let maker = ScriptedMaker()
        let store = Store()
        maker.result = { call in
            // The reload has ended by the second try.
            store.exportAllowed = call > 1
            guard call == 1 else { return Data("call \(call)".utf8) }
            store.save([zone])
            return first
        }
        let job = job(maker, store)
        start(job, store)
        await job.finished()
        #expect(try contents(job.file) == "call 2")
        #expect(maker.circles == [[], [zone]] && store.reads == 2)
        #expect(store.writes == 1 && !job.failed)
        job.close()
    }

    /// The first result is made under old rules, empty or not, and a deletion starts while it is made.
    @Test(arguments: [nil, Data("old rules".utf8)])
    func aDeletionStartedDuringAResultUnderOldRulesReadsAndMakesNothingMore(first: Data?) async {
        let maker = ScriptedMaker()
        let store = Store()
        maker.result = { _ in
            store.save([zone])
            store.delete()
            return first
        }
        let job = job(maker, store)
        start(job, store)
        await job.finished()
        #expect(maker.circles.count == 1 && store.reads == 1)
        #expect(job.file == nil && !job.busy && !job.failed && store.writes == 0)
    }

    @Test(arguments: [nil, Data("old rules".utf8)])
    func aDeletionStartedDuringTheNextReadStartsNoFurtherMaker(first: Data?) async {
        let maker = ScriptedMaker()
        let store = Store()
        maker.result = { _ in
            store.save([zone])
            return first
        }
        store.duringRead = { read in
            if read == 2 { store.delete() }
        }
        let job = job(maker, store)
        start(job, store)
        await job.finished()
        #expect(maker.circles.count == 1 && store.reads == 2)
        #expect(job.file == nil && !job.busy && !job.failed && store.writes == 0)
    }

    @Test func aCancelDuringAnEmptyResultEndsTheExportWithoutAMessage() async {
        let maker = ScriptedMaker()
        let store = Store()
        let job = job(maker, store)
        maker.result = { _ in
            store.save([zone])
            job.cancel()
            return nil
        }
        start(job, store)
        await job.finished()
        #expect(maker.circles.count == 1)
        #expect(job.file == nil && !job.busy && !job.failed && store.writes == 0)
    }

    @Test func aCancelDuringAnEmptyResultUnderOldRulesRunsNothingMore() async {
        let maker = Maker(empty: true)
        let store = Store()
        let job = job(maker, store)
        start(job, store)
        await maker.waitForCall(1)
        store.save([zone])
        job.cancel()
        await maker.release()
        await job.finished()
        #expect(job.file == nil && !job.busy && job.failure == nil)
        #expect(await maker.circles.count == 1)
    }

    @Test func aRevisionAnnouncedAfterPublicationClosesTheShare() async throws {
        let maker = Maker()
        let store = Store()
        let job = job(maker, store)
        start(job, store)
        await maker.waitForCall(1)
        await maker.release()
        await job.finished()
        let file = try #require(job.file)

        job.rulesChanged(to: 1)
        #expect(job.file != nil)
        job.rulesChanged(to: 2)
        #expect(job.file == nil)
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
    }

    @Test func aRevisionAnnouncedWhileTheExportRunsLetsItFinishUnderTheNewRules() async throws {
        let maker = Maker()
        let store = Store()
        let job = job(maker, store)
        start(job, store)
        await maker.waitForCall(1)
        store.save([zone])
        job.rulesChanged(to: store.revision)
        try #require(job.busy)
        await maker.release()
        await maker.waitForCall(2)
        await maker.release()
        await job.finished()
        #expect(try contents(job.file) == "call 2")
        job.close()
    }

    @Test func rulesThatCannotBeReadFailTheExport() async throws {
        struct Unreadable: Error {}
        let job = GPXExportJob(maker: { _, _, _, _ in Data("x".utf8) })
        job.start(day: day, points: [], rules: { throw Unreadable() }, revisionNow: { 1 }, allowed: { true })
        await job.finished()
        #expect(job.file == nil && job.failed)
    }
}
