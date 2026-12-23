import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// Cancel while picked files are read, and the second preview shown when zones or deletions changed.
@MainActor @Suite struct CancelFilesTests {
    private func file(in directory: TempDirectory) throws -> URL {
        let url = directory.url.appendingPathComponent("a.gpx")
        try syntheticGPX([(march1, 8)]).write(to: url)
        return url
    }

    /// Cancel is heard at once, before the read in hand has finished, and the preview that lands after it is dropped.
    @Test func aCancelThatLandsAsThePreviewCompletesLeavesNoPreview() async throws {
        let store = try PhoneStore.inMemory()
        let directory = try TempDirectory()
        let previewer = HeldPreviewer(store.pointSink)
        let previews = ImportPreviews()
        let failures = MessageBox()
        let finished = Latch()
        var cancelled: Bool?
        previews.startFiles(
            [try file(in: directory)], sink: store.pointSink, previewer: previewer,
            failed: { failures.messages.append($0) },
            finished: {
                cancelled = $0
                finished.open()
            })
        #expect(previews.fileChecking == "Checking files")
        await previewer.entered.wait()
        #expect(previews.fileChecking == "Checking a.gpx" && previews.files.isEmpty)
        _ = previews.cancelFiles()
        #expect(previews.fileChecking == "Stopping", "Cancel is acknowledged before the read finishes")
        previewer.release.open()
        await finished.wait()
        #expect(cancelled == true)
        #expect(previews.fileChecking == nil && previews.files.isEmpty && failures.messages.isEmpty)
        #expect(previews.takeFiles().isEmpty)
    }

    @Test func theSecondPreviewShowsTheCountsUnderTheNewZones() async throws {
        let store = try PhoneStore.inMemory()
        let importer = GPXImporter(sink: store.pointSink)
        let plan = try await importer.prepare(syntheticGPX([(march1, 8)]), fileID: "a.gpx", previewer: store.pointSink)
        let zone = ZoneCircle(centre: Coordinate(latitude: 10, longitude: -30), radiusMetres: 20)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Z", circle: zone))

        let previews = ImportPreviews()
        let failures = MessageBox()
        let cancelled = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            previews.refreshFiles(
                [plan], sink: store.pointSink, previewer: store.pointSink,
                failed: { failures.messages.append($0) }, finished: { done.resume(returning: $0) })
            #expect(previews.fileChecking == "Checking files again")
        }
        #expect(!cancelled && failures.messages.isEmpty && previews.fileChecking == nil)
        #expect(previews.files.map(\.title) == ["a.gpx"])
        #expect(try #require(previews.files.first).preview.receipt.droppedInZone > 0)
        let fresh = try #require(previews.takeFiles().first)
        let summary = try await importer.importPlan(fresh, checkingWith: store.pointSink)
        #expect(!summary.rulesChanged && summary.receipt == fresh.preview.receipt)
    }

    @Test func aCancelDuringTheSecondPreviewLeavesNoStaleImport() async throws {
        let store = try PhoneStore.inMemory()
        let plan = try await GPXImporter(sink: store.pointSink)
            .prepare(syntheticGPX([(march1, 8)]), fileID: "a.gpx", previewer: store.pointSink)
        let previewer = HeldPreviewer(store.pointSink)
        let previews = ImportPreviews()
        let finished = Latch()
        var cancelled: Bool?
        previews.refreshFiles(
            [plan], sink: store.pointSink, previewer: previewer, failed: { _ in },
            finished: {
                cancelled = $0
                finished.open()
            })
        await previewer.entered.wait()
        _ = previews.cancelFiles()
        previewer.release.open()
        await finished.wait()
        #expect(cancelled == true)
        #expect(previews.fileChecking == nil && previews.files.isEmpty && previews.takeFiles().isEmpty)
    }
}
