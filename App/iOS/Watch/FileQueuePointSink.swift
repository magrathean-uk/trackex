import Foundation
import TrackexCore
import TrackexWatchSync

/// The pilot's `PointSink` (replaced in M04): every commit is one file in `directory`, written atomically,
/// and only then recorded in `ack.json`, so a watch batch is acknowledged (through `AckTracker`, contiguously)
/// only after its points are on disk. A throw leaves the batch unrecorded and the watch resends it.
actor FileQueuePointSink: PointSink {
    static let ackFileName = "ack.json"

    private let directory: URL
    private var tracker: AckTracker

    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ack = directory.appendingPathComponent(Self.ackFileName)
        if let data = try? Data(contentsOf: ack) {
            tracker = try JSONDecoder().decode(AckTracker.self, from: data)
        } else {
            tracker = AckTracker()
        }
    }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        switch origin {
        case .watch(let key):
            if tracker.contains(key) {
                return PointSinkReceipt(ackedSeq: tracker.ackedSeq(installID: key.installID), repeatedBatch: true)
            }
            let body = try WatchPayloadCodec.encode(WatchBatch(installID: key.installID, seq: key.seq, points: points))
            let name = "watch-\(key.installID.uuidString)-\(String(format: "%010d", key.seq)).json"
            try body.write(to: directory.appendingPathComponent(name), options: .atomic)
            var updated = tracker
            let outcome = try updated.record(key)
            try save(updated)
            tracker = updated
            return PointSinkReceipt(stored: points.count, ackedSeq: outcome.ackedSeq)
        default:
            guard !points.isEmpty else { return PointSinkReceipt() }
            var lines = Data()
            for point in points {
                lines.append(try WatchPayloadCodec.encode(point))
                lines.append(0x0A)
            }
            let millis = Int(points[0].timestamp.timeIntervalSince1970 * 1000)
            let name = "\(origin.source.rawValue)-\(millis)-\(UUID().uuidString).jsonl"
            try lines.write(to: directory.appendingPathComponent(name), options: .atomic)
            return PointSinkReceipt(stored: points.count)
        }
    }

    func ackedSeq(installID: UUID) async throws -> Int {
        tracker.ackedSeq(installID: installID)
    }

    private func save(_ tracker: AckTracker) throws {
        let data = try JSONEncoder().encode(tracker)
        try data.write(to: directory.appendingPathComponent(Self.ackFileName), options: .atomic)
    }
}
