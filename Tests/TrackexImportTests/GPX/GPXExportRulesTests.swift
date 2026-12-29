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

/// The store as the export sees it: the rules a read returns, and the revision read at publication.
@MainActor private final class Store {
    var rules = GPXExportRules(clipCircles: [], revision: 1)
    var revision: Int64 = 1
    var writes = 0
    var calls = 0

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

    private func start(_ job: GPXExportJob, _ store: Store) {
        job.start(
            day: day, points: [], rules: { await MainActor.run { store.rules } }, revisionNow: { store.revision },
            allowed: { true })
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

    /// #181: "nothing to write" under rules that changed meanwhile is no answer; the export runs again.
    @Test func nothingToWriteUnderOldRulesRunsAgainUnderTheNewOnes() async throws {
        let store = Store()
        let zone = zone
        // Nothing to write under the first rules, which change during that very call.
        let job = GPXExportJob(
            maker: { _, _, circles, _ in
                await MainActor.run { () -> Data? in
                    store.calls += 1
                    guard circles.isEmpty else { return Data("new rules".utf8) }
                    store.save([zone])
                    return nil
                }
            },
            writer: { data, day in
                store.writes += 1
                return GPXTempFile.write(data, day: day)
            })
        start(job, store)
        await job.finished()
        #expect(job.failure == nil && !job.busy)
        #expect(try contents(job.file) == "new rules")
        #expect(store.calls == 2 && store.writes == 1)
        job.close()
    }

    @Test func nothingToWriteUnderRulesThatKeepChangingStopsAtTheLimit() async {
        let store = Store()
        let job = GPXExportJob(maker: { _, _, _, _ in
            await MainActor.run { () -> Data? in
                store.calls += 1
                store.save([])
                return nil
            }
        })
        start(job, store)
        await job.finished()
        #expect(store.calls == GPXExportJob.maxAttempts)
        #expect(job.file == nil && job.failure == .couldNotMake)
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
