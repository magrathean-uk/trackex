import Foundation
import TrackexCore
import TrackexStore

/// A temporary directory removed when the value is released.
final class TempDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trackex-import-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

/// A sink that stores nothing, reports every point as stored and counts its commits.
actor ReceiptSink: PointSink {
    private(set) var commits = 0

    func ackedSeq(installID: UUID) async throws -> Int { 0 }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        commits += 1
        return PointSinkReceipt(stored: points.count)
    }
}

/// Passes commits on to another sink, except the second, which fails as a full disk does.
actor FailingSecondCommit: PointSink {
    private let sink: any PointSink
    private var commits = 0

    init(_ sink: any PointSink) { self.sink = sink }

    func ackedSeq(installID: UUID) async throws -> Int { 0 }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        commits += 1
        if commits == 2 { throw CocoaError(.fileWriteOutOfSpace) }
        return try await sink.commit(points, origin: origin, endOfStream: endOfStream)
    }
}
