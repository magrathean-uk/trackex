import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// The review findings on the import preview (N22): what is committed equals what was shown.
@Suite struct PreviewCommitTests {
    /// Finding 5: a zone added after the preview stops the commit; the refreshed preview is what commits.
    @Test func gpxCommitStopsWhenZonesChangedAndTheRefreshedPlanCommits() async throws {
        let store = try PhoneStore.inMemory()
        let importer = GPXImporter(sink: store.pointSink, utcOffsetMinutes: { _ in 0 })
        let plan = try await importer.prepare(syntheticGPX([(march1, 8)]), fileID: "a.gpx", previewer: store.pointSink)
        #expect(plan.preview.receipt.droppedInZone == 0)
        let zone = ZoneCircle(centre: Coordinate(latitude: 10.0, longitude: -30.0), radiusMetres: 20)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Z", circle: zone))

        let stale = try await importer.importPlan(plan, checkingWith: store.pointSink)
        #expect(stale.rulesChanged)
        #expect(stale.tracksImported == 0)
        #expect(try await store.pendingPoints().isEmpty)

        let fresh = try #require(try await importer.refreshed([plan], previewer: store.pointSink).first)
        #expect(fresh.preview.receipt.droppedInZone > 0)
        let summary = try await importer.importPlan(fresh, checkingWith: store.pointSink)
        #expect(!summary.rulesChanged)
        #expect(summary.receipt == fresh.preview.receipt)
    }

    @Test func aDeletionBeforeTheGpxWriteInvalidatesThePreview() async throws {
        let store = try PhoneStore.inMemory()
        let importer = GPXImporter(sink: store.pointSink, utcOffsetMinutes: { _ in 0 })
        let plan = try await importer.prepare(gpxFixture("two-segments-1.1.gpx"), fileID: "track", previewer: store.pointSink)
        let day = try #require(plan.preview.firstDay)
        let previewer = DeletingGPXPreviewer(store: store, day: day)

        let result = try await importer.importPlan(plan, checkingWith: previewer)
        #expect(result.rulesChanged)
        #expect(result.tracksImported == 0)
        #expect(try await store.pendingPoints().isEmpty)
    }

    /// Finding 3: two files with the same points share one duplicate set, so the previews add up to the
    /// commits.
    @Test func overlappingFilesShareOneDuplicateSet() async throws {
        let store = try PhoneStore.inMemory()
        let importer = GPXImporter(sink: store.pointSink, utcOffsetMinutes: { _ in 0 })
        let data = syntheticGPX([(march1, 8)])
        var seen: Set<StoredPointKey> = []
        let first = try await importer.prepare(data, fileID: "a.gpx", previewer: store.pointSink, seen: &seen)
        let second = try await importer.prepare(data, fileID: "b.gpx", previewer: store.pointSink, seen: &seen)
        #expect(first.preview.receipt.stored == 8)
        #expect(second.preview.receipt == PointSinkReceipt(stored: 0, duplicates: 8))

        let a = try await importer.importPlan(first, checkingWith: store.pointSink)
        let b = try await importer.importPlan(second, checkingWith: store.pointSink)
        #expect(a.receipt == first.preview.receipt)
        #expect(b.receipt == second.preview.receipt)
    }

    /// Finding 4: a route that arrives after the preview is not committed by its confirmation; the next run
    /// imports it.
    @Test func healthConfirmationCommitsOnlyThePreviewedRoutes() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        let first = UUID()
        health.save(first, healthRoute(count: 6))
        let importer = makeImporter(health, store)
        let plan = try await importer.preview(with: store.pointSink)
        let late = UUID()
        health.save(late, healthRoute(count: 4, start: healthStart.addingTimeInterval(3_600)))

        let (report, error) = await importer.importRoutes(of: plan)
        #expect(error == nil)
        #expect(report.routesImported == 1)
        #expect(report.stored == plan.preview.receipt.stored)
        #expect(try await store.isRouteImported(first))
        #expect(try await !store.isRouteImported(late))

        let next = try await importer.run()
        #expect(next.routesImported == 1)
        #expect(try await store.isRouteImported(late))
    }

    /// Finding 4: previewed routes a background run imported first are skipped and counted.
    @Test func healthConfirmationSkipsRoutesABackgroundRunTook() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute(count: 6))
        health.save(UUID(), healthRoute(count: 6, start: healthStart.addingTimeInterval(3_600)))
        let importer = makeImporter(health, store)
        let plan = try await importer.preview(with: store.pointSink)
        _ = try await importer.run()
        let anchor = try await store.healthAnchor()

        let (report, error) = await importer.importRoutes(of: plan)
        #expect(error == nil)
        #expect(report.routesSeen == 2)
        #expect(report.routesAlreadyImported == 2)
        #expect(report.routesImported == 0)
        #expect(try await store.healthAnchor() == anchor)
    }

    /// Finding 2: the confirmed run tells its caller when it starts; registration happens once per process.
    @Test func confirmedRunCallsOnStartAndRegistersDeliveryOnce() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute(count: 6))
        let importer = makeImporter(health, store)
        let coordinator = HealthImportCoordinator(source: health, importer: importer)
        let plan = try await importer.preview(with: store.pointSink)
        let started = Latch()
        let outcome = await coordinator.run(confirmed: plan) { started.open() }
        guard case let .imported(report) = outcome else { Issue.record("not imported: \(outcome)"); return }
        #expect(report.routesImported == 1)
        await started.wait()
        #expect(health.registrations == 0)
        await coordinator.registerBackgroundDelivery()
        await coordinator.registerBackgroundDelivery()
        #expect(health.registrations == 1)
    }

    @Test func aLaterRegistrationRetriesAnEnableFailureOnce() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth(failFirstRegistration: true)
        let coordinator = HealthImportCoordinator(source: health, importer: makeImporter(health, store))

        await coordinator.registerBackgroundDelivery()
        #expect(health.registrations == 1)
        await coordinator.registerBackgroundDelivery()
        await coordinator.registerBackgroundDelivery()
        #expect(health.registrations == 2)
    }
}

private struct DeletingGPXPreviewer: ImportPreviewing {
    let store: PhoneStore
    let day: LocalDay

    func preview(
        _ points: [Point], origin: PointOrigin, endOfStream: Bool, excluding seen: Set<StoredPointKey>
    ) async throws -> CommitPreview {
        try await store.pointSink.preview(points, origin: origin, endOfStream: endOfStream, excluding: seen)
    }

    func rulesRevision() async throws -> StoreRulesRevision {
        let revision = try await store.pointSink.rulesRevision()
        _ = try await store.deleteLocally(.day(day))
        return revision
    }
}

/// Finding 1: upgrades keep Health background delivery; new installs wait for a confirmation.
@Suite struct HealthConfirmationTests {
    private func defaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: "trackex.test.\(UUID().uuidString)"))
    }

    @Test func anInstallThatHadAskedBeforePreviewsCountsAsConfirmed() throws {
        let confirmation = HealthConfirmation(defaults: try defaults())
        confirmation.settleUpgrade(askedBefore: true, importedBefore: false)
        #expect(confirmation.isConfirmed)
    }

    @Test func aNewInstallStaysUnconfirmedAfterAskingUntilARunStarts() throws {
        let confirmation = HealthConfirmation(defaults: try defaults())
        confirmation.settleUpgrade(askedBefore: false, importedBefore: false)
        // Asked at onboarding under the new app, preview cancelled: the next launch settles nothing again.
        confirmation.settleUpgrade(askedBefore: true, importedBefore: false)
        #expect(!confirmation.isConfirmed)
        confirmation.confirm()
        #expect(confirmation.isConfirmed)
    }
}

/// The screen's preview state (findings 2, 6, 8 and 9).
@MainActor
@Suite struct ImportPreviewsTests {
    @Test func cancelWinsOverAResultThatLandsLate() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute(count: 6))
        let previewer = HeldPreviewer(store.pointSink)
        let previews = ImportPreviews()
        let read = Task { await previews.readHealth(makeImporter(health, store), previewer: previewer) }
        await previewer.entered.wait()
        _ = previews.cancelHealth()
        previewer.release.open()
        #expect(await read.value == .cancelled)
        #expect(previews.health == nil)
    }

    @Test func healthPreviewShowsRouteProgressWhileReading() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute(count: 6))
        let previewer = HeldPreviewer(store.pointSink)
        let previews = ImportPreviews()
        let read = Task { await previews.readHealth(makeImporter(health, store), previewer: previewer) }
        await previewer.entered.wait()
        for _ in 0..<100 where previews.healthProgress == nil { await Task.yield() }
        #expect(previews.healthProgress?.total == 1)
        previewer.release.open()
        #expect(await read.value == .ready)
        #expect(previews.healthProgress == nil)
    }

    @Test func anEmptyFirstPreviewIsOfferedOnlyBeforeConfirmation() async throws {
        let store = try PhoneStore.inMemory()
        let importer = makeImporter(FakeHealth(), store)
        let previews = ImportPreviews()
        #expect(await previews.readHealth(importer, previewer: store.pointSink) == .empty)
        #expect(previews.health == nil)
        #expect(await previews.readHealth(importer, previewer: store.pointSink, offerEmpty: true) == .ready)
        #expect(previews.health?.routeIDs.isEmpty == true)
    }

    /// U-F7: files previewed together are held in memory until Import or Cancel, so their combined size is capped.
    @Test func filesPreviewedTogetherShareACombinedSizeLimit() async throws {
        let dir = try TempDirectory()
        // Two of these fit under the combined limit, three do not.
        let each = ImportPreviews.maximumCombinedBytes * 2 / 5
        #expect(each <= GPXImporter.maximumFileBytes)
        var urls: [URL] = []
        for name in ["a", "b", "c"] {
            let url = dir.url.appendingPathComponent("\(name).gpx")
            // Trailing whitespace after the root element is valid XML: a real file of the wanted size.
            var data = syntheticGPX([(march1, 4)])
            data.append(Data(repeating: 0x20, count: each))
            try data.write(to: url)
            urls.append(url)
        }
        let store = try PhoneStore.inMemory()
        let previews = ImportPreviews()
        let failures = MessageBox()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            previews.startFiles(
                urls, sink: store.pointSink, previewer: store.pointSink,
                failed: { failures.messages.append($0) }, finished: { _ in done.resume() })
        }
        #expect(previews.files.map(\.title) == ["a.gpx", "b.gpx"])
        #expect(failures.messages.count == 1)
        #expect(failures.messages.allSatisfy { $0.contains("together") })
    }

    /// APP-13: a file the importer refuses (above the per-file limit, or not GPX) keeps no preview, so it does not
    /// use up the combined allowance of the valid file chosen after it.
    @Test func aRejectedFileDoesNotUseUpTheCombinedAllowance() async throws {
        let dir = try TempDirectory()
        func write(_ name: String, padding: Int, valid: Bool) throws -> URL {
            let url = dir.url.appendingPathComponent(name)
            var data = valid ? syntheticGPX([(march1, 4)]) : Data("not a gpx file".utf8)
            data.append(Data(repeating: 0x20, count: padding))
            try data.write(to: url)
            return url
        }
        let oversized = try write("big.gpx", padding: GPXImporter.maximumFileBytes + 1_000_000, valid: true)
        let malformed = try write("bad.gpx", padding: 24_000_000, valid: false)
        let nearLimit = try write("ok.gpx", padding: GPXImporter.maximumFileBytes - 50_000, valid: true)
        let store = try PhoneStore.inMemory()
        let previews = ImportPreviews()
        let failures = MessageBox()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            previews.startFiles(
                [oversized, malformed, nearLimit], sink: store.pointSink, previewer: store.pointSink,
                failed: { failures.messages.append($0) }, finished: { _ in done.resume() })
        }
        #expect(previews.files.map(\.title) == ["ok.gpx"])
        #expect(failures.messages.count == 2)
        #expect(failures.messages.allSatisfy { !$0.contains("together") })
    }

    @Test func aBusyConfirmationLeavesThePreviewInPlace() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute(count: 6))
        let previews = ImportPreviews()
        #expect(await previews.readHealth(makeImporter(health, store), previewer: store.pointSink) == .ready)
        #expect(previews.takeHealth(blocked: true) == nil)
        #expect(previews.health != nil)
        #expect(previews.takeHealth(blocked: false) != nil)
        #expect(previews.health == nil)
    }
}

/// The store's dry run, held after it has answered until `release` opens (a Cancel lands meanwhile).
final class HeldPreviewer: ImportPreviewing, @unchecked Sendable {
    let entered = Latch()
    let release = Latch()
    private let inner: GRDBPointSink

    init(_ inner: GRDBPointSink) {
        self.inner = inner
    }

    func preview(
        _ points: [Point], origin: PointOrigin, endOfStream: Bool, excluding seen: Set<StoredPointKey>
    ) async throws -> CommitPreview {
        // Held after the store has answered: the result has arrived, the screen has not shown it yet.
        let result = try await inner.preview(points, origin: origin, endOfStream: endOfStream, excluding: seen)
        entered.open()
        await release.wait()
        return result
    }

    func rulesRevision() async throws -> StoreRulesRevision { try await inner.rulesRevision() }
}

/// Messages collected on the main actor from the preview's `failed` callback.
@MainActor final class MessageBox {
    var messages: [String] = []
}

@MainActor @Suite struct CancelFilesTests {
    /// Cancel on a read in progress says so at once, before the read in hand has finished, and ends with `cancelled`.
    @Test func cancelWhileReadingShowsStoppingAndFinishesCancelled() async throws {
        let store = try PhoneStore.inMemory()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-cancel-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("a.gpx")
        try syntheticGPX([(march1, 8)]).write(to: file)

        let previews = ImportPreviews()
        var outcome: Bool?
        previews.startFiles([file], sink: store.pointSink, previewer: store.pointSink, failed: { _ in },
                            finished: { outcome = $0 })
        #expect(previews.fileChecking == "Checking files")
        _ = previews.cancelFiles()
        #expect(previews.fileChecking == "Stopping", "Cancel is acknowledged before the read finishes")
        for _ in 0..<1000 where outcome == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(outcome == true)
        #expect(previews.fileChecking == nil && previews.files.isEmpty)
    }
}
