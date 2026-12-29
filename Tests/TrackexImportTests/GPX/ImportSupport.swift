import Foundation
import Synchronization
import TrackexCore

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

/// A sink that stores nothing: it counts the commits and reports their points as stored.
final class ReceiptSink: PointSink {
    private let count = Mutex(0)

    var commits: Int { count.withLock { $0 } }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        count.withLock { $0 += 1 }
        return PointSinkReceipt(stored: points.count)
    }

    func ackedSeq(installID: UUID) async throws -> Int { 0 }
}

/// Passes commits on to `sink`, except the second one, which fails as on a full disk.
actor FailingSecondCommit: PointSink {
    let sink: any PointSink
    private var commits = 0

    init(_ sink: any PointSink) { self.sink = sink }

    func ackedSeq(installID: UUID) async throws -> Int { 0 }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        commits += 1
        if commits == 2 { throw CocoaError(.fileWriteOutOfSpace) }
        return try await sink.commit(points, origin: origin, endOfStream: endOfStream)
    }
}
