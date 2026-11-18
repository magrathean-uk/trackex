import Foundation
import TrackexCore

/// What one Timeline file import did.
public struct TimelineImportReport: Sendable, Hashable {
    /// Positions read from the file and handed to the sink.
    public var pointsRead = 0
    public var stored = 0
    public var droppedInZone = 0
    public var droppedByTombstone = 0
    public var duplicates = 0
    /// Entries (or path points) that were skipped: not a usable position, a time outside 1990 to 2100,
    /// or a known accuracy worse than 100 m.
    public var unknownEntries = 0

    public init() {}

    mutating func add(_ receipt: PointSinkReceipt) {
        stored += receipt.stored
        droppedInZone += receipt.droppedInZone
        droppedByTombstone += receipt.droppedByTombstone
        duplicates += receipt.duplicates
    }
}

/// Imports a Google Timeline export as source `timeline` through `PointSink`: the legacy Takeout
/// `Records.json` and the on-device export (`semanticSegments` with `timelinePath`). The file is
/// read in chunks; only one entry and one commit batch are in memory at a time.
public struct TimelineImporter: Sendable {
    /// Points per commit for `Records.json`.
    public static let recordBatchSize = 2000

    private let sink: any PointSink
    private let batchSize: Int
    private let utcOffsetMinutes: @Sendable (Date) -> Int

    /// `utcOffsetMinutes` files points whose time carries no zone (`Records.json` times ending in `Z`
    /// and `timestampMs`) under the owner's local day; offsets written in the file are kept.
    public init(
        sink: any PointSink, batchSize: Int = TimelineImporter.recordBatchSize,
        utcOffsetMinutes: @escaping @Sendable (Date) -> Int = { TimeZone.current.secondsFromGMT(for: $0) / 60 }
    ) {
        self.sink = sink
        self.batchSize = max(1, batchSize)
        self.utcOffsetMinutes = utcOffsetMinutes
    }

    /// Imports the file; throws `TimelineImportError` for a file that is not a Timeline export or
    /// ends early. Points committed before a failure stay, and re-importing adds no second copy.
    public func importFile(at url: URL, progress: (@Sendable (TimelineImportReport) -> Void)? = nil) async throws
        -> TimelineImportReport {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var stream = TimelineJSONStream(handle: handle)
        var report = TimelineImportReport()
        var records: [Point] = []
        var segmentIndex = 0
        var segmentPoints = 0

        while let (section, bytes) = try stream.next() {
            switch section {
            case .locations:
                guard let object = decode(bytes), let point = TimelineParsing.recordPoint(object, localOffset: utcOffsetMinutes) else {
                    report.unknownEntries += 1
                    continue
                }
                records.append(point)
                report.pointsRead += 1
                if records.count >= batchSize {
                    report.add(try await commitRecords(&records, last: false))
                    progress?(report)
                }
            case .semanticSegments, .topLevelArray:
                guard let object = decode(bytes) else {
                    report.unknownEntries += 1
                    continue
                }
                let (points, skipped) = TimelineParsing.segmentPoints(object)
                report.unknownEntries += skipped
                guard !points.isEmpty else { continue }
                segmentIndex += 1
                report.pointsRead += points.count
                segmentPoints += points.count
                let routeID = "segment-\(points[0].timestamp.timeIntervalSince1970)-\(segmentIndex)"
                report.add(try await sink.commit(points, origin: .timeline(routeID: routeID), endOfStream: true))
                progress?(report)
            }
        }
        guard stream.foundSection else { throw TimelineImportError.noTimelineData }
        if report.pointsRead > segmentPoints { report.add(try await commitRecords(&records, last: true)) }
        progress?(report)
        return report
    }

    /// Records are one time-ordered stream; each batch is sorted so a slightly shuffled file filters correctly.
    private func commitRecords(_ records: inout [Point], last: Bool) async throws -> PointSinkReceipt {
        let batch = records.sorted { $0.timestamp < $1.timestamp }
        records.removeAll(keepingCapacity: true)
        return try await sink.commit(batch, origin: .timeline(routeID: "records"), endOfStream: last)
    }

    private func decode(_ bytes: Data) -> [String: Any]? {
        // The pool matters: this runs in an async context, where bridged objects would otherwise pile up.
        autoreleasepool { (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] }
    }
}
