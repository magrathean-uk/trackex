import CoreGPX
import Foundation
import TrackexCore

/// Why a GPX file was refused. Nothing is committed when one is thrown.
public enum GPXImportError: Error, Equatable, LocalizedError, Sendable {
    case notGPX
    case noTrackPoints
    case missingTime(count: Int)

    public var errorDescription: String? {
        switch self {
        case .notGPX: "This file is not a readable GPX 1.0 or 1.1 file."
        case .noTrackPoints: "This GPX file has no track points."
        case .missingTime(let count):
            "\(count) track point\(count == 1 ? " has" : "s have") no time, so the file was not imported."
        }
    }
}

public struct GPXImportSummary: Sendable, Hashable {
    public var tracks: Int
    public var segments: Int
    public var parsedPoints: Int
    public var receipt: PointSinkReceipt

    public init(tracks: Int, segments: Int, parsedPoints: Int, receipt: PointSinkReceipt) {
        self.tracks = tracks
        self.segments = segments
        self.parsedPoints = parsedPoints
        self.receipt = receipt
    }
}

/// Imports GPX 1.0 and 1.1 tracks as source `gpx` through `PointSink`, one route per track.
public struct GPXImporter: Sendable {
    private let sink: any PointSink

    public init(sink: any PointSink) {
        self.sink = sink
    }

    /// Parses `data` into one point list per track. `break_before` is set on the first point of every
    /// segment; speed is the file's when present, else distance over time to the previous point (the
    /// first point of a segment takes its successor's). Throws before returning anything when a
    /// track point has no time.
    public static func parse(_ data: Data) throws -> [[Point]] {
        let tracks = try GPXTrackReader.read(data)
        let missing = tracks.reduce(0) { $0 + $1.reduce(0) { $0 + $1.filter { $0.time == nil }.count } }
        guard tracks.contains(where: { $0.contains { !$0.isEmpty } }) else { throw GPXImportError.noTrackPoints }
        guard missing == 0 else { throw GPXImportError.missingTime(count: missing) }
        return tracks.map { segments in
            segments.filter { !$0.isEmpty }.flatMap(Self.points(of:))
        }.filter { !$0.isEmpty }
    }

    /// Commits every track of the file. `fileID` names the file; routes are `<fileID>#<track index>`.
    public func importFile(_ data: Data, fileID: String) async throws -> GPXImportSummary {
        let tracks = try Self.parse(data)
        var total = PointSinkReceipt()
        for (index, points) in tracks.enumerated() {
            let r = try await sink.commit(points, origin: .gpx(routeID: "\(fileID)#\(index)"), endOfStream: true)
            total.stored += r.stored
            total.droppedInZone += r.droppedInZone
            total.droppedByTombstone += r.droppedByTombstone
            total.duplicates += r.duplicates
        }
        let segmentCount = try GPXTrackReader.read(data).reduce(0) { $0 + $1.filter { !$0.isEmpty }.count }
        return GPXImportSummary(
            tracks: tracks.count, segments: segmentCount, parsedPoints: tracks.reduce(0) { $0 + $1.count },
            receipt: total)
    }

    private static func points(of segment: [GPXFix]) -> [Point] {
        let raw = segment.enumerated().map { i, fix in
            Point(
                timestamp: fix.time ?? Date(timeIntervalSince1970: 0), utcOffsetMinutes: 0,
                latitude: fix.latitude, longitude: fix.longitude, altitude: fix.elevation,
                horizontalAccuracy: -1, speed: fix.speed.map { $0 >= 0 ? $0 : -1 } ?? -1,
                course: fix.course ?? -1, source: .gpx, breakBefore: i == 0)
        }
        var derived = [Double](repeating: -1, count: raw.count)
        for i in 1..<max(raw.count, 1) {
            let dt = raw[i].timestamp.timeIntervalSince(raw[i - 1].timestamp)
            if dt > 0 { derived[i] = raw[i].distance(to: raw[i - 1]) / dt }
        }
        if derived.count > 1 { derived[0] = derived[1] }
        return raw.enumerated().map { i, p in
            var p = p
            if segment[i].speed == nil { p.speed = derived[i] }
            return p
        }
    }
}

struct GPXFix {
    var latitude: Double
    var longitude: Double
    var elevation: Double?
    var time: Date?
    var speed: Double?
    var course: Double?
}

/// Reads CoreGPX (1.1 model, or the legacy model for 1.0 so `speed` and `course` survive).
enum GPXTrackReader {
    /// tracks, then segments, then fixes.
    static func read(_ data: Data) throws -> [[[GPXFix]]] {
        if declaredVersion(data) == "1.0" {
            guard let root = GPXParser(withData: data).legacyParsingData() else { throw GPXImportError.notGPX }
            // CoreGPX's 1.0 reader drops `speed` and `course`, so they come from a second pass over the XML.
            var extras = TrackPointExtras.read(data)[...]
            return root.tracks.map {
                $0.segments.map {
                    $0.points.compactMap { point in
                        let extra = extras.popFirst() ?? (nil, nil)
                        return fix(point, speed: extra.0, course: extra.1)
                    }
                }
            }
        }
        guard let root = GPXParser(withData: data).parsedData() else { throw GPXImportError.notGPX }
        return root.tracks.map { $0.segments.map { $0.points.compactMap(fix) } }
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

/// `(speed, course)` of every `trkpt` in document order (GPX 1.0 children).
private final class TrackPointExtras: NSObject, XMLParserDelegate {
    private var result: [(Double?, Double?)] = []
    private var current: (Double?, Double?)?
    private var text = ""

    static func read(_ data: Data) -> [(Double?, Double?)] {
        let reader = TrackPointExtras()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.parse()
        return reader.result
    }

    func parser(
        _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
        attributes: [String: String] = [:]
    ) {
        if name == "trkpt" { current = (nil, nil) }
        text = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name {
        case "speed": current?.0 = Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        case "course": current?.1 = Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        case "trkpt":
            if let current { result.append(current) }
            current = nil
        default: break
        }
    }
}
