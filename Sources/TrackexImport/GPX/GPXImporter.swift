import CoreGPX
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
    /// Rewriting the file's prefixed names would need far more memory than the file itself (`GPXNamespace`).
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

/// Receipts only count completed transactions. The next track failed before committing.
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
/// the file is parsed and the total is known, then after every committed track.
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
    /// Tracks committed; fewer than `tracks` only when the import was cancelled or the zones or deletions
    /// changed since the preview (`receipt` counts those).
    public var tracksImported: Int
    public var cancelled: Bool
    /// The zones or deletions changed since the preview, so the import stopped before the next track.
    public var rulesChanged: Bool

    public init(
        tracks: Int, segments: Int, parsedPoints: Int, receipt: PointSinkReceipt, skippedPoints: Int = 0,
        tracksImported: Int? = nil, cancelled: Bool = false, rulesChanged: Bool = false
    ) {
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
    /// Files above this size are refused: the XML tree is held in memory, many times the file size, and an
    /// iPhone ends an app that grows past about a gigabyte or two. Estimated, not measured on a device.
    public static let maximumFileBytes = 25_000_000

    private let sink: any PointSink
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
    /// A cancelled task stops between tracks: each track is one whole commit, so what was written stays
    /// and the summary says how many tracks that was; importing the file again adds only the rest.
    public func importFile(
        _ data: Data, fileID: String, progress: (@Sendable (GPXImportProgress) -> Void)? = nil
    ) async throws -> GPXImportSummary {
        try await commit(Self.parseCounting(data, utcOffsetMinutes: utcOffsetMinutes), fileID: fileID, progress: progress)
    }

    func commit(
        _ parsed: Parsed, fileID: String, progress: (@Sendable (GPXImportProgress) -> Void)?,
        rules: StoreRulesRevision? = nil, rulesUnchanged: (() async throws -> Bool)? = nil
    ) async throws -> GPXImportSummary {
        let totalPoints = parsed.tracks.reduce(0) { $0 + $1.count }
        var total = PointSinkReceipt()
        var done = 0
        var imported = 0
        var cancelled = false
        var rulesChanged = false
        progress?(GPXImportProgress(done: 0, total: totalPoints))
        for (index, points) in parsed.tracks.enumerated() {
            if Task.isCancelled {
                cancelled = true
                break
            }
            let r: PointSinkReceipt
            do {
                if let rulesUnchanged, try await !rulesUnchanged() {
                    rulesChanged = true
                    break
                }
                // A separate task lets a track finish atomically even when the caller cancels.
                let sink = sink
                let origin = Self.origin(fileID, index)
                r = try await Task {
                    if let rules, let checked = sink as? any RulesCheckedSink {
                        return try await checked.commit(points, origin: origin, endOfStream: true, rules: rules)
                    }
                    return try await sink.commit(points, origin: origin, endOfStream: true)
                }.value
            } catch StoreError.rulesChanged where rules != nil {
                rulesChanged = true
                break
            } catch where imported > 0 {
                throw GPXPartialFailure(tracksImported: imported, tracks: parsed.tracks.count,
                                        receipt: total, underlying: error)
            }
            total.stored += r.stored
            total.droppedInZone += r.droppedInZone
            total.droppedByTombstone += r.droppedByTombstone
            total.duplicates += r.duplicates
            imported += 1
            done += points.count
            progress?(GPXImportProgress(done: done, total: totalPoints))
        }
        return GPXImportSummary(
            tracks: parsed.tracks.count, segments: parsed.segments, parsedPoints: totalPoints, receipt: total,
            skippedPoints: parsed.skipped, tracksImported: imported, cancelled: cancelled, rulesChanged: rulesChanged)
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
    /// Whether the time's instant (before rounding to the millisecond) is in 1990 to 2100; nil when the
    /// time is CoreGPX's reading, which is checked as it stands.
    var timeInRange: Bool?
    var speed: Double?
    var course: Double?
    /// The capture offset a Trackex export kept (`trackex:offset`); nil for any other file, which takes the
    /// importer's local offset.
    var utcOffsetMinutes: Int?
}

/// Reads CoreGPX (1.1 model, or the legacy model for 1.0 so `speed` and `course` survive).
enum GPXTrackReader {
    /// tracks, then segments, then fixes. Times come from the raw `<time>` text (`GPXTime`), because
    /// CoreGPX reads every time as UTC and drops a UTC offset and fractional seconds; a time that
    /// text cannot give (unparseable, or the raw pass does not line up) keeps CoreGPX's value.
    /// `positionless` counts the points dropped because they have no latitude or longitude.
    static func read(_ file: Data) throws -> (tracks: [[[GPXFix]]], positionless: Int) {
        let data = try GPXNamespace.unprefixed(file) ?? file
        let raw = try RawTrack.read(data)
        let isLegacy = declaredVersion(data) == "1.0"
        let tracks: [[[GPXFix?]]]
        if isLegacy {
            guard let root = GPXParser(withData: data).legacyParsingData() else { throw GPXImportError.notGPX }
            tracks = root.tracks.enumerated().map { t, track in
                track.segments.enumerated().map { s, segment in
                    // CoreGPX's 1.0 reader drops `speed` and `course`, so they come from the second pass over the XML.
                    let extras = raw.points(track: t, segment: s)
                    let aligned = extras?.count == segment.points.count ? extras : nil
                    return segment.points.enumerated().map { i, point in
                        fix(point, speed: aligned?[i].speed, course: aligned?[i].course)
                    }
                }
            }
        } else {
            guard let root = GPXParser(withData: data).parsedData() else { throw GPXImportError.notGPX }
            tracks = root.tracks.map { $0.segments.map { $0.points.map(fix) } }
        }
        let corrected = tracks.enumerated().map { t, track in
            track.enumerated().map { s, segment in
                correctingTimes(of: segment, from: raw.points(track: t, segment: s))
            }
        }
        return (corrected, tracks.joined().joined().filter { $0 == nil }.count)
    }

    /// One segment's fixes with each time replaced by the one parsed from its raw text (a GPX point with no
    /// GPX `time` child is untimed, whatever CoreGPX made of a vendor one); a point without a
    /// position is dropped, as CoreGPX's reader does. The raw list is built by the rule that gives CoreGPX
    /// its points (one entry per point, positionless ones included), so it lines up point for point; if a
    /// segment's counts still differ, that segment alone keeps CoreGPX's times.
    private static func correctingTimes(of segment: [GPXFix?], from raw: [RawPoint]?) -> [GPXFix] {
        let fixes = segment.compactMap { $0 }
        guard let raw, raw.count == segment.count else { return fixes }
        return zip(segment, raw).compactMap { fix, entry in
            guard var fix else { return nil }
            guard entry.isGPX else { return fix }
            fix.utcOffsetMinutes = entry.utcOffsetMinutes
            if let text = entry.time {
                if let exact = GPXTime.parseChecked(text) {
                    fix.time = exact.date
                    fix.timeInRange = exact.inRange
                } else if entry.hasForeignTime {
                    fix.time = nil  // CoreGPX may have read the vendor time instead of the unreadable GPX one.
                }
            } else {
                fix.time = nil  // no GPX `time` child: whatever CoreGPX read is a vendor element.
            }
            return fix
        }
    }

    private static func declaredVersion(_ data: Data) -> String? {
        let head = String(bytes: data.prefix(4096), encoding: .utf8) ?? ""
        guard let tag = head.range(of: "<gpx"), let end = head[tag.upperBound...].firstIndex(of: ">") else { return nil }
        let attrs = head[tag.upperBound..<end]
        guard let v = attrs.range(of: "version=") else { return nil }
        let rest = attrs[v.upperBound...].dropFirst()
        return String(rest.prefix { $0 != "\"" && $0 != "'" })
    }

    private static func fix(_ p: GPXTrackPoint) -> GPXFix? {
        guard let lat = p.latitude, let lon = p.longitude else { return nil }
        return GPXFix(
            latitude: lat, longitude: lon, elevation: p.elevation, time: p.time,
            speed: p.extensions.flatMap { number(named: "speed", in: $0.children) },
            course: p.extensions.flatMap { number(named: "course", in: $0.children) })
    }

    private static func fix(_ p: GPXLegacyTrackPoint, speed: Double?, course: Double?) -> GPXFix? {
        guard let lat = p.latitude, let lon = p.longitude else { return nil }
        return GPXFix(
            latitude: lat, longitude: lon, elevation: p.elevation, time: p.time,
            speed: speed, course: course)
    }

    /// First numeric element called `name` (any namespace prefix) in the extension tree.
    private static func number(named name: String, in elements: [GPXExtensionsElement]) -> Double? {
        for e in elements {
            let matches = e.name == name || e.name.hasSuffix(":" + name)
            if matches, let t = e.text, let v = Double(t.trimmingCharacters(in: .whitespacesAndNewlines)) { return v }
            if let v = number(named: name, in: e.children) { return v }
        }
        return nil
    }
}
