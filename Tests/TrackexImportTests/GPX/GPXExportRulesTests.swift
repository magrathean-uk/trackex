import Foundation
import Testing
import TrackexCore
@testable import TrackexImport

/// A maker that writes a fresh file per call, records the circles it was given and parks until released.
private actor Maker {
    private(set) var circles: [[ZoneCircle]] = []
    private(set) var urls: [URL] = []
    private var gate: CheckedContinuation<Void, Never>?
    private var entered: CheckedContinuation<Void, Never>?

    func make(_ clip: [ZoneCircle]) async -> GPXTempFile? {
        guard let url = try? GPXExporter.writeFile(
            Data("x".utf8), named: "t.gpx", in: FileManager.default.temporaryDirectory)
        else { return nil }
        circles.append(clip)
        urls.append(url)
        await withCheckedContinuation { continuation in
            gate = continuation
            entered?.resume()
            entered = nil
        }
        return GPXTempFile(url: url)
    }

    /// Returns once call `n` is parked.
    func waitForCall(_ n: Int) async {
        if circles.count >= n, gate != nil { return }
        await withCheckedContinuation { entered = $0 }
    }

    func release() { gate?.resume(); gate = nil }
}

@MainActor private final class RulesBox {
    var value = GPXExportRules(clipCircles: [])
    var reads = 0
}

/// GPX export reads the rules when it runs and drops a file made under rules that changed meanwhile (#211).
@MainActor @Suite struct GPXExportRulesTests {
    private let day = LocalDay(year: 2026, month: 3, day: 14)!
    private let zone = ZoneCircle(centre: Coordinate(latitude: 10, longitude: -30), radiusMetres: 100)

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test func aZoneSavedWhileTheFileIsMadeDeletesItAndTheExportRunsUnderTheNewRules() async throws {
        let maker = Maker()
        let box = RulesBox()
        let job = GPXExportJob { _, _, circles, _ in await maker.make(circles) }
        job.start(day: day, points: [], rules: { await MainActor.run { box.value } }, allowed: { true })

        await maker.waitForCall(1)
        box.value = GPXExportRules(clipCircles: [zone])
        await maker.release()
        await maker.waitForCall(2)
        let first = try #require(await maker.urls.first)
        #expect(!exists(first))
        #expect(job.file == nil)
        #expect(await maker.circles == [[], [zone]])

        await maker.release()
        await job.finished()
        let file = try #require(job.file)
        #expect(file.url == (await maker.urls.last))
        job.close()
    }

    @Test func aNewRulesRevisionDropsTheFileEvenWhenTheListsReadTheSame() async throws {
        let maker = Maker()
        let box = RulesBox()
        box.value = GPXExportRules(clipCircles: [], revision: 7)
        let job = GPXExportJob { _, _, circles, _ in await maker.make(circles) }
        job.start(day: day, points: [], rules: { await MainActor.run { box.value } }, allowed: { true })

        await maker.waitForCall(1)
        box.value = GPXExportRules(clipCircles: [], revision: 8)
        await maker.release()
        await maker.waitForCall(2)
        let first = try #require(await maker.urls.first)
        #expect(!exists(first))
        await maker.release()
        await job.finished()
        #expect(job.file?.url == (await maker.urls.last))
        job.close()
    }

    @Test func rulesThatKeepChangingNeverReachTheShareSheet() async throws {
        let maker = Maker()
        let box = RulesBox()
        let job = GPXExportJob { _, _, circles, _ in await maker.make(circles) }
        job.start(day: day, points: [], rules: { await MainActor.run { box.value } }, allowed: { true })

        for call in 1...GPXExportJob.maxAttempts {
            await maker.waitForCall(call)
            box.value = GPXExportRules(clipCircles: Array(repeating: zone, count: call))
            await maker.release()
        }
        await job.finished()
        #expect(job.file == nil && job.failed)
        for url in await maker.urls { #expect(!exists(url)) }
    }

    @Test func rulesThatCannotBeReadAgainDropTheFile() async throws {
        struct Unreadable: Error {}
        let maker = Maker()
        let box = RulesBox()
        let job = GPXExportJob { _, _, circles, _ in await maker.make(circles) }
        job.start(day: day, points: [], rules: {
            try await MainActor.run {
                box.reads += 1
                if box.reads > 1 { throw Unreadable() }
                return box.value
            }
        }, allowed: { true })
        await maker.waitForCall(1)
        await maker.release()
        await job.finished()
        #expect(job.file == nil && job.failed)
        let url = try #require(await maker.urls.first)
        #expect(!exists(url))
    }
}
