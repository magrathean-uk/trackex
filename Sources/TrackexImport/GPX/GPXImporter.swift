import Foundation
import TrackexCore
import TrackexStore

/// Why a GPX file was refused. Nothing is committed when one is thrown.
public enum GPXImportError: Error, Equatable, LocalizedError, Sendable {
    case notGPX
    case noTrackPoints
    case missingTime(count: Int)
    /// The file is above `GPXImporter.maximumFileBytes`; `megabytes` is its size, rounded up.
    case tooLarge(megabytes: Int)
    /// The files previewed together would be above `ImportPreviews.maximumCombinedBytes`; `limitMegabytes` is that limit.
    case combinedTooLarge(limitMegabytes: Int)
    /// A namespace name is far longer than a real one. The parser hands the name over with every element, so a long
    /// one would make a small file very slow to read.
    case namespacesTooLarge

    public var errorDescription: String? {
        switch self {
        case .notGPX: "This file is not a readable GPX 1.0 or 1.1 file."
        case .noTrackPoints: "This GPX file has no track points."
        case .missingTime(let count):
            "\(count) track point\(count == 1 ? " has" : "s have") no time, so the file was not imported."
        case .tooLarge(let megabytes):
            "This GPX file is \(megabytes) MB, which is too big to import in one go. "
                + "Split it into files under \(GPXImporter.maximumFileBytes / 1_000_000) MB and import them one at a time."
        case .combinedTooLarge(let limit):
            "This file was left out because the files chosen together are over \(limit) MB. "
                + "Choose fewer files at a time."
        case .namespacesTooLarge:
            "This GPX file's XML namespaces make it too big to read, so it was not imported."
        }
    }
}

/// Receipts only count completed transactions. The track after `tracksImported` failed, before its first block or part way.
public struct GPXPartialFailure: LocalizedError {
    public let tracksImported: Int
    public let tracks: Int
    public let receipt: PointSinkReceipt
    public let underlying: any Error

    public var errorDescription: String? {
        "Imported \(tracksImported) of \(tracks) tracks and stored \(receipt.stored) points before stopping. "
            + underlying.localizedDescription
    }
}

/// How far a GPX import has got: points committed of the points parsed. Sent first with `done` 0, once
/// the file is parsed and the total is known, then after every committed block (`GPXImporter.pointsPerBlock`).
public struct GPXImportProgress: Sendable, Hashable {
    public var done: Int
    public var total: Int

    public init(done: Int, total: Int) {
        self.done = done
        self.total = total
    }
}

public struct GPXImportSummary: Sendable, Hashable {
    /// Tracks in the file.
    public var tracks: Int
    public var segments: Int
    public var parsedPoints: Int
    public var receipt: PointSinkReceipt
    /// Track points left out: no position, or a position or time that cannot be right (outside 1990 to 2100).
    public var skippedPoints: Int
    /// Tracks committed whole; fewer than `tracks` only when the import was cancelled or the zones or deletions
    /// changed since the preview.
    public var tracksImported: Int
    /// Points committed of `parsedPoints`, the blocks of a track not finished included (`receipt` counts those).
    public var pointsDone: Int
    /// Points left out because another recording of the same time is held already (`RecordingCut`).
    public var overlappingPoints: Int
    public var cancelled: Bool
    /// The zones or deletions changed since the preview, so the import stopped before the next block.
    public var rulesChanged: Bool

    public init(
        tracks: Int, segments: Int, parsedPoints: Int, receipt: PointSinkReceipt, skippedPoints: Int = 0,
        tracksImported: Int? = nil, pointsDone: Int? = nil, overlappingPoints: Int = 0, cancelled: Bool = false,
        rulesChanged: Bool = false
    ) {
        self.overlappingPoints = overlappingPoints
        self.pointsDone = pointsDone ?? parsedPoints
        self.tracksImported = tracksImported ?? tracks
        self.cancelled = cancelled
        self.rulesChanged = rulesChanged
        self.tracks = tracks
        self.segments = segments
        self.parsedPoints = parsedPoints
        self.receipt = receipt
        self.skippedPoints = skippedPoints
    }
}

/// Imports GPX 1.0 and 1.1 tracks as source `gpx` through `PointSink`, one route per track.
public struct GPXImporter: Sendable {
    /// Files above this size are refused: the file and all its points are in memory during an import, and an iPhone
    /// ends an app that grows too large. The reader itself keeps no XML tree. Not measured on a device.
    public static let maximumFileBytes = 25_000_000

    let sink: any PointSink
    let utcOffsetMinutes: @Sendable (Date) -> Int

    /// When a point has no Trackex capture offset, `utcOffsetMinutes` supplies the local offset used
    /// to choose its day.
    public init(
        sink: any PointSink,
        utcOffsetMinutes: @escaping @Sendable (Date) -> Int = { TimeZone.current.secondsFromGMT(for: $0) / 60 }
    ) {
        self.sink = sink
        self.utcOffsetMinutes = utcOffsetMinutes
    }

    struct Parsed: Sendable {
        var tracks: [[Point]]
        var segments: Int
        var skipped: Int
    }

    /// Parses `data` into one point list per track. `break_before` is set on the first point of every
    /// segment; speed is the file's when present, else distance over time to the previous point (the
    /// first point of a segment takes its successor's). Throws before returning anything when a
    /// track point has no time. Points with an impossible position or a time outside 1990 to 2100
    /// are left out.
    public static func parse(
        _ data: Data, utcOffsetMinutes: (Date) -> Int = { TimeZone.current.secondsFromGMT(for: $0) / 60 }
    ) throws -> [[Point]] {
        try parseCounting(data, utcOffsetMinutes: utcOffsetMinutes).tracks
    }

    /// `parse` plus the number of non-empty segments and of track points left out.
    static func parseCounting(_ data: Data, utcOffsetMinutes: (Date) -> Int) throws -> Parsed {
        let (tracks, positionless) = try GPXTrackReader.read(data)
        let missing = tracks.reduce(0) { $0 + $1.reduce(0) { $0 + $1.filter { $0.time == nil }.count } }
        guard tracks.contains(where: { $0.contains { !$0.isEmpty } }) else { throw GPXImportError.noTrackPoints }
        guard missing == 0 else { throw GPXImportError.missingTime(count: missing) }
        var segments = 0
        var skipped = positionless
        let parsed = tracks.map { track in
            track.filter { !$0.isEmpty }.flatMap { segment -> [Point] in
                let result = Self.points(of: segment, utcOffsetMinutes: utcOffsetMinutes)
                skipped += result.skipped
                if !result.points.isEmpty { segments += 1 }
                return result.points
            }
        }.filter { !$0.isEmpty }
        return Parsed(tracks: parsed, segments: segments, skipped: skipped)
    }

    /// Reads the file off the main actor, refuses one above `maximumFileBytes`, then imports it.
    public func importFile(
        at url: URL, fileID: String, progress: (@Sendable (GPXImportProgress) -> Void)? = nil
    ) async throws -> GPXImportSummary {
        try await importFile(Self.read(url), fileID: fileID, progress: progress)
    }

    /// The file's bytes, read off the main actor; a file above `maximumFileBytes` is refused.
    static func read(_ url: URL) async throws -> Data {
        try await Task.detached(priority: .userInitiated) { () throws -> Data in
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= Self.maximumFileBytes else {
                throw GPXImportError.tooLarge(megabytes: (size + 999_999) / 1_000_000)
            }
            return try Data(contentsOf: url, options: .mappedIfSafe)
        }.value
    }

    static func origin(_ fileID: String, _ track: Int) -> PointOrigin {
        .gpx(routeID: "\(fileID)#\(track)")
    }

    /// Commits every track of the file. `fileID` names the file; routes are `<fileID>#<track index>`.
    /// A cancelled task stops between blocks: each block is one whole commit, so what was written stays
    /// and the summary says how many points that was; importing the file again adds only the rest.
    public func importFile(
        _ data: Data, fileID: String, progress: (@Sendable (GPXImportProgress) -> Void)? = nil
    ) async throws -> GPXImportSummary {
        try await commit(Self.parseCounting(data, utcOffsetMinutes: utcOffsetMinutes), fileID: fileID, progress: progress)
    }

    /// One segment as points; fixes with an impossible position or time are dropped first (and counted),
    /// so the derived speeds only ever see usable neighbours.
    private static func points(of segment: [GPXFix], utcOffsetMinutes: (Date) -> Int)
        -> (points: [Point], skipped: Int) {
        let usable = segment.filter { fix in
            guard let time = fix.time else { return false }
            return (fix.timeInRange ?? ImportSanity.plausible(time))
                && ImportSanity.validCoordinate(fix.latitude, fix.longitude)
        }
        let raw = usable.enumerated().map { i, fix in
            let time = fix.time ?? Date(timeIntervalSince1970: 0)
            return Point(
                timestamp: time, utcOffsetMinutes: fix.utcOffsetMinutes ?? utcOffsetMinutes(time),
                latitude: fix.latitude, longitude: fix.longitude, altitude: ImportSanity.altitude(fix.elevation),
                horizontalAccuracy: -1, speed: ImportSanity.nonNegative(fix.speed),
                course: ImportSanity.course(fix.course), source: .gpx, breakBefore: i == 0)
        }
        var derived = [Double](repeating: -1, count: raw.count)
        for i in 1..<max(raw.count, 1) {
            let dt = raw[i].timestamp.timeIntervalSince(raw[i - 1].timestamp)
            if dt > 0 { derived[i] = raw[i].distance(to: raw[i - 1]) / dt }
        }
        if derived.count > 1 { derived[0] = derived[1] }
        let points = raw.enumerated().map { i, p in
            var p = p
            if !(usable[i].speed?.isFinite ?? false) { p.speed = derived[i] }
            return p
        }
        return (points, segment.count - usable.count)
    }
}

struct GPXFix {
    var latitude: Double
    var longitude: Double
    var elevation: Double?
    var time: Date?
    /// Whether the time's instant (before rounding to the millisecond) is in 1990 to 2100; nil when the time was
    /// read leniently, which is checked as it stands. An unreadable time is out of range.
    var timeInRange: Bool?
    var speed: Double?
    var course: Double?
    /// The capture offset a Trackex export kept (`trackex:offset`); nil for any other file, which takes the
    /// importer's local offset.
    var utcOffsetMinutes: Int?
}
