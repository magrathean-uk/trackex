import Foundation

/// What the second XML pass keeps of one track point: `speed` and `course` (CoreGPX's 1.0 reader drops
/// them) and the raw text of its own `<time>`.
struct RawPoint {
    var speed: Double?
    var course: Double?
    var time: String?
    /// A Trackex export's `trackex:offset` extension: the point's capture offset in minutes.
    var utcOffsetMinutes: Int?
    /// Whether the point is a GPX `trkpt`; a vendor element of that name keeps CoreGPX's reading.
    var isGPX = true
    /// Whether the point also has a `time` child outside the GPX namespace.
    var hasForeignTime = false
}

/// The points of a file in the shape CoreGPX gives them: tracks, then segments, then points. CoreGPX matches
/// plain element names (it does not read namespaces): `trk` under the root, `trkseg` under it, and `trkpt`
/// under that, whatever else wraps or follows them. This pass uses the same names, so a vendor element in
/// `extensions`, or a waypoint, route point or metadata time, never lines up with a point.
struct RawTrack {
    var segments: [[RawPoint]] = []

    static func read(_ data: Data) throws -> [RawTrack] {
        let reader = RawTrackReader()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = reader
        guard parser.parse() else { throw GPXImportError.notGPX }
        return reader.tracks
    }
}

extension [RawTrack] {
    /// The points of one segment, or nil when the file has no such segment.
    func points(track: Int, segment: Int) -> [RawPoint]? {
        guard indices.contains(track), self[track].segments.indices.contains(segment) else { return nil }
        return self[track].segments[segment]
    }
}

private final class RawTrackReader: NSObject, XMLParserDelegate {
    private static let gpxNamespaces: Set<String> = [
        "", "http://www.topografix.com/GPX/1/1", "http://www.topografix.com/GPX/1/0"
    ]
    /// The capture offsets a `trackex:offset` may restore, in whole minutes: -12:00 to +14:00, inside what every
    /// hub accepts. Anything else (out of range, not a whole number, too large for `Int`) is ignored and the
    /// importer's offset applies.
    static let offsetRange = -12 * 60...14 * 60

    var tracks: [RawTrack] = []
    /// Qualified names of the open elements, document element first.
    private var path: [String] = []
    /// Own text of each open element.
    private var texts: [String] = []
    /// Whether the open `time` child of the current point is a GPX `time` (its text is read at its end).
    private var timeIsGPX = false
    /// Whether the open point is a GPX `trkpt`; a vendor element of that name keeps CoreGPX's reading.
    private var pointIsGPX = false

    private var inSegment: Bool { path.count == 3 && path[1] == "trk" && path[2] == "trkseg" }
    /// Whether the open element is a direct child of a real track point.
    private var isPointChild: Bool {
        path.count == 5 && path[1] == "trk" && path[2] == "trkseg" && path[3] == "trkpt"
    }

    func parser(
        _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
        attributes: [String: String] = [:]
    ) {
        let qName = qualifiedName ?? name
        let isGPX = Self.gpxNamespaces.contains(namespaceURI ?? "")
        if path.count == 1, qName == "trk" {
            tracks.append(RawTrack())
        } else if path.count == 2, path[1] == "trk", qName == "trkseg", !tracks.isEmpty {
            tracks[tracks.count - 1].segments.append([])
        } else if inSegment, qName == "trkpt", !tracks.isEmpty, !tracks[tracks.count - 1].segments.isEmpty {
            tracks[tracks.count - 1].segments[tracks[tracks.count - 1].segments.count - 1]
                .append(RawPoint(isGPX: isGPX))
            pointIsGPX = isGPX
        }
        if path.count == 4, path[1] == "trk", path[2] == "trkseg", path[3] == "trkpt", qName == "time" {
            timeIsGPX = pointIsGPX && isGPX
            if pointIsGPX && !isGPX, let t = tracks.indices.last,
                let s = tracks[t].segments.indices.last, let p = tracks[t].segments[s].indices.last {
                tracks[t].segments[s][p].hasForeignTime = true
            }
        }
        path.append(qName)
        texts.append("")
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard !texts.isEmpty else { return }
        texts[texts.count - 1] += string
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard let qName = path.last, let text = texts.last else { return }
        defer {
            path.removeLast()
            texts.removeLast()
        }
        if path.count == 6, path[1] == "trk", path[2] == "trkseg", path[3] == "trkpt", path[4] == "extensions",
            pointIsGPX, namespaceURI == GPXExporter.extensionNamespace, name == "offset",
            let t = tracks.indices.last, let s = tracks[t].segments.indices.last,
            let p = tracks[t].segments[s].indices.last,
            let minutes = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
            Self.offsetRange.contains(minutes) {
            tracks[t].segments[s][p].utcOffsetMinutes = minutes
        }
        guard isPointChild, pointIsGPX, Self.gpxNamespaces.contains(namespaceURI ?? ""), let t = tracks.indices.last,
            let s = tracks[t].segments.indices.last, let p = tracks[t].segments[s].indices.last
        else { return }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch qName {
        case "speed": tracks[t].segments[s][p].speed = Double(value)
        case "course": tracks[t].segments[s][p].course = Double(value)
        // Only the point's own GPX children (the last `time` wins, as in CoreGPX), never a nested or vendor one.
        case "time" where timeIsGPX: tracks[t].segments[s][p].time = text
        default: break
        }
    }
}
