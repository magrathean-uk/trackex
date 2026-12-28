import Foundation
import TrackexCore
import TrackexStore

extension GPXImporter {
    /// Points in one commit. A long track goes in as several, so recording and the screens never wait for a whole
    /// file, the progress moves and a cancel is heard. The zone filter carries over from one block to the next, so
    /// the blocks store what the whole track would.
    static let pointsPerBlock = 2_000

    /// What has been committed of one file.
    private struct Tally {
        var receipt = PointSinkReceipt()
        var done = 0
        var overlapping = 0

        mutating func add(_ r: PointSinkReceipt) {
            receipt.stored += r.stored
            receipt.droppedInZone += r.droppedInZone
            receipt.droppedByTombstone += r.droppedByTombstone
            receipt.duplicates += r.duplicates
        }
    }

    private enum TrackEnd { case whole, cancelled, rulesChanged }

    func commit(
        _ parsed: Parsed, fileID: String, progress: (@Sendable (GPXImportProgress) -> Void)?,
        rules: StoreRulesRevision? = nil, rulesUnchanged: (() async throws -> Bool)? = nil
    ) async throws -> GPXImportSummary {
        let totalPoints = parsed.tracks.reduce(0) { $0 + $1.count }
        let sink = (self.sink as? any ImportRunSink)?.expectingPoints(totalPoints) ?? self.sink
        var tally = Tally()
        var imported = 0
        var end = TrackEnd.whole
        progress?(GPXImportProgress(done: 0, total: totalPoints))
        for (index, points) in parsed.tracks.enumerated() {
            let origin = Self.origin(fileID, index)
            let before = tally.done
            do {
                let cut = try await RecordingCut.committing(points, source: .gpx, to: sink)
                end = try await Self.commit(
                    cut.points, origin: origin, to: sink, rules: rules, rulesUnchanged: rulesUnchanged, into: &tally
                ) { progress?(GPXImportProgress(done: $0, total: totalPoints)) }
                if end == .whole, cut.overlapping > 0 {
                    tally.overlapping += cut.overlapping
                    tally.done += cut.overlapping
                    progress?(GPXImportProgress(done: tally.done, total: totalPoints))
                }
            } catch {
                if tally.done > before { await Self.endTrack(origin, sink, into: &tally) }
                guard tally.done > 0 else { throw error }
                throw GPXPartialFailure(tracksImported: imported, tracks: parsed.tracks.count,
                                        receipt: tally.receipt, underlying: error)
            }
            if end != .whole {
                if tally.done > before { await Self.endTrack(origin, sink, into: &tally) }
                break
            }
            imported += 1
        }
        if end == .whole { await finishImportRun(of: sink, reading: parsed.tracks) }
        return GPXImportSummary(
            tracks: parsed.tracks.count, segments: parsed.segments, parsedPoints: totalPoints, receipt: tally.receipt,
            skippedPoints: parsed.skipped, tracksImported: imported, pointsDone: tally.done,
            overlappingPoints: tally.overlapping, cancelled: end == .cancelled, rulesChanged: end == .rulesChanged)
    }

    // Commits one track a block at a time; before each block a cancel or changed rules stop it.
    // swiftlint:disable:next function_parameter_count
    private static func commit(
        _ points: [Point], origin: PointOrigin, to sink: any PointSink, rules: StoreRulesRevision?,
        rulesUnchanged: (() async throws -> Bool)?, into tally: inout Tally, progress: (Int) -> Void
    ) async throws -> TrackEnd {
        for start in stride(from: 0, to: points.count, by: pointsPerBlock) {
            if Task.isCancelled { return .cancelled }
            if let rulesUnchanged, try await !rulesUnchanged() { return .rulesChanged }
            let end = min(start + pointsPerBlock, points.count)
            let block = Array(points[start..<end])
            do {
                // A separate task lets a block finish atomically even when the caller cancels.
                let receipt = try await Task {
                    if let rules, let checked = sink as? any RulesCheckedSink {
                        return try await checked.commit(block, origin: origin, endOfStream: end == points.count, rules: rules)
                    }
                    return try await sink.commit(block, origin: origin, endOfStream: end == points.count)
                }.value
                tally.add(receipt)
            } catch StoreError.rulesChanged where rules != nil {
                return .rulesChanged
            }
            tally.done += block.count
            progress(tally.done)
        }
        return .whole
    }

    /// Ends a track stopped between two blocks. The last point of the block before is still held in the stream's
    /// filter state, waiting for its successor: this stores it, under the zones and deletions in force now. When it
    /// cannot be written it stays held, and importing the file again stores it.
    private static func endTrack(_ origin: PointOrigin, _ sink: any PointSink, into tally: inout Tally) async {
        guard let receipt = await Task(operation: {
            try? await sink.commit([], origin: origin, endOfStream: true)
        }).value else { return }
        tally.add(receipt)
    }
}
