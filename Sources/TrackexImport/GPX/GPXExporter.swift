import Foundation
import TrackexCore

/// Writes one local day as a GPX 1.1 file: one track, one segment per continuous run.
///
/// Speed goes in a `trackex:speed` extension (metres per second), because GPX 1.1 has no `<speed>`
/// element on a track point, and the capture offset in `trackex:offset` (minutes east of UTC), so each
/// point keeps its local day; `GPXImporter` reads both back and other readers ignore them. Elevation and
/// speed are written only where the stored point has them. Times are UTC ISO 8601 with fractional seconds.
public enum GPXExporter {
    public static let extensionNamespace = "https://trackex.app/gpx/1"

    /// `trackex-YYYY-MM-DD.gpx`.
    public static func fileName(for day: LocalDay) -> String { "trackex-\(day).gpx" }

    /// The GPX file for `day`, or nil when nothing is left to export.
    ///
    /// Points hidden by a higher-priority source are left out, as on the map. Segments split where the
    /// map splits (breaks, arrivals, gaps over ten minutes, source switches) and wherever a clip circle
    /// removes a point or lies across the edge between two, so no line is implied through one. The clip
    /// circles are the zones, plus each deleted area for the points recorded before it (`PurgedArea`), so its
    /// rounding guard holds for old points and a later route through a removed zone is exported (#75).
    public static func data(
        for day: LocalDay, points: [Point], clipCircles: [ZoneCircle], purgedAreas: [PurgedArea] = []
    ) -> Data? {
        let segments = segments(of: points, clipCircles: clipCircles, purgedAreas: purgedAreas)
        guard !segments.isEmpty else { return nil }
        var xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <gpx version="1.1" creator="Trackex" xmlns="http://www.topografix.com/GPX/1/1" \
            xmlns:trackex="\(extensionNamespace)">
            <trk>
            <name>\(escape("Trackex \(day)"))</name>

            """
        for segment in segments {
            xml += "<trkseg>\n"
            for point in segment { xml += trackPoint(writtenForm(of: point)) }
            xml += "</trkseg>\n"
        }
        xml += "</trk>\n</gpx>\n"
        return Data(xml.utf8)
    }

    /// The start of every export folder's name (`GPXTempFile.removeLeftovers`).
    static let folderPrefix = "trackex-gpx-"

    /// Writes `data` as `name` in a fresh directory under `base`, unreadable while the phone is locked
    /// (unless already open); a failed write leaves no directory.
    public static func writeFile(_ data: Data, named name: String, in base: URL) throws -> URL {
        let directory = base.appendingPathComponent(folderPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let url = directory.appendingPathComponent(name)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
            return url
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    /// The day's segments exactly as the map draws them (`RouteSegments`, over the displayed points),
    /// cut further wherever the map clips: a point inside a clip circle is dropped, and an edge that
    /// passes inside a circle (`CircleClip.crosses`) ends the segment even when both ends are outside.
    ///
    /// Privacy is judged on both forms of every point: the stored value (what the map clips) and the
    /// written value (what a reader sees), so a point is dropped if either is inside a circle. Edges are
    /// tested with the stored coordinates and with the written ones, each as drawn straight and as drawn
    /// by a reader that wraps longitude the short way, against each circle and its copies 360 degrees
    /// either side. A written edge that jumps across the antimeridian where the stored one does not
    /// (longitude 180 written as -180) also ends the segment.
    static func segments(of points: [Point], clipCircles: [ZoneCircle], purgedAreas: [PurgedArea] = []) -> [[Point]] {
        // An area clips a point recorded before it, and an edge whose later end was (`PurgedArea.scrub`).
        func circles(for point: Point) -> [ZoneCircle] {
            ZoneSet(circles: PurgedArea.circles(for: point, zones: clipCircles, areas: purgedAreas)).circles
        }
        var result: [[Point]] = []
        for segment in RouteSegments.split(DisplayedPoints.displayed(PurgedArea.scrub(points, areas: purgedAreas))) {
            var current: [Point] = []
            for stored in segment {
                let written = writtenForm(of: stored)
                let pointCircles = circles(for: stored)
                let zones = ZoneSet(circles: pointCircles)
                if isInside(stored, zones) || isInside(written, zones) {
                    if !current.isEmpty { result.append(current) }
                    current = []
                    continue
                }
                if let last = current.last,
                   endsSegment(from: last, to: stored, circles: last.timestamp > stored.timestamp ? circles(for: last) : pointCircles) {
                    result.append(current)
                    current = []
                }
                current.append(stored)
            }
            if !current.isEmpty { result.append(current) }
        }
        return result
    }

    /// Whether the edge between two kept stored points must not be written as one segment.
    private static func endsSegment(from a: Point, to b: Point, circles: [ZoneCircle]) -> Bool {
        let (wa, wb) = (writtenForm(of: a), writtenForm(of: b))
        if abs(wb.longitude - wa.longitude) > 180, abs(b.longitude - a.longitude) <= 180 { return true }
        // Half a world apart, both ways round are equally short: a reader may draw either, so never join.
        if isHalfWorld(b.longitude - a.longitude) || isHalfWorld(wb.longitude - wa.longitude) { return true }
        return [(a, b), (wa, wb)].contains { from, to in
            edgeCrosses(from: from.coordinate, to: to.coordinate, circles: circles)
        }
    }

    private static func isHalfWorld(_ delta: Double) -> Bool {
        abs(abs(delta).truncatingRemainder(dividingBy: 360) - 180) < 1e-9
    }

    /// Whether the edge, wrapped the short way round or drawn straight in raw degrees, passes inside any circle.
    /// `CircleClip` runs an edge the short way (`ZoneGeometry`); a straight edge over 180 degrees long goes the
    /// long way, which its two halves split at the raw midpoint trace exactly, each being under 180 degrees.
    private static func edgeCrosses(from a: Coordinate, to b: Coordinate, circles: [ZoneCircle]) -> Bool {
        var paths = [[a, b]]
        if abs(b.longitude - a.longitude) > 180 {
            paths.append([a, Coordinate(latitude: (a.latitude + b.latitude) / 2, longitude: (a.longitude + b.longitude) / 2), b])
        }
        return circles.contains { circle in
            paths.contains { path in
                zip(path, path.dropFirst()).contains { CircleClip.crosses(from: $0, to: $1, circle: circle) }
            }
        }
    }

    /// Whether the point, or the same place on the other side of the antimeridian, is in a zone.
    private static func isInside(_ point: Point, _ zones: ZoneSet) -> Bool {
        guard !zones.isEmpty else { return false }
        return [0.0, 360, -360].contains { shift in
            var p = point
            p.longitude += shift
            return zones.contains(p)
        }
    }

    /// The point with the latitude and longitude exactly as `trackPoint` writes them, longitude brought
    /// into GPX 1.1's range of -180 up to (not including) 180.
    private static func writtenForm(of point: Point) -> Point {
        var p = point
        var longitude = p.longitude
        if longitude >= 180 { longitude -= 360 }
        if longitude < -180 { longitude += 360 }
        p.latitude = Double(number(p.latitude)) ?? p.latitude
        p.longitude = Double(number(longitude)) ?? longitude
        return p
    }

    private static func trackPoint(_ p: Point) -> String {
        var s = "<trkpt lat=\"\(number(p.latitude))\" lon=\"\(number(p.longitude))\">\n"
        if let altitude = p.altitude, altitude.isFinite { s += "<ele>\(number(altitude))</ele>\n" }
        s += "<time>\(time(p.timestamp))</time>\n"
        // The capture offset keeps each point on its own local day when Trackex imports the file again.
        s += "<extensions>"
        if p.speed.isFinite, p.speed >= 0 { s += "<trackex:speed>\(number(p.speed))</trackex:speed>" }
        s += "<trackex:offset>\(p.utcOffsetMinutes)</trackex:offset></extensions>\n"
        return s + "</trkpt>\n"
    }

    /// Shortest decimal that reads back as the same value, never in exponent form.
    private static func number(_ value: Double) -> String {
        let text = "\(value)"
        guard text.contains("e") || text.contains("E") else { return text }
        return String(format: "%.9f", value)
    }

    /// UTC ISO 8601 with milliseconds, from the instant in whole milliseconds.
    private static func time(_ date: Date) -> String {
        let milliseconds = Int((date.timeIntervalSince1970 * 1000).rounded())
        var seconds = milliseconds / 1000
        var fraction = milliseconds % 1000
        if fraction < 0 {
            fraction += 1000
            seconds -= 1
        }
        let whole = Date(timeIntervalSince1970: Double(seconds)).formatted(Date.ISO8601FormatStyle(timeZone: .gmt))
        return String(whole.dropLast()) + String(format: ".%03dZ", fraction)
    }

    static func escape(_ text: String) -> String {
        var out = ""
        for ch in text {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            default: out.append(ch)
            }
        }
        return out
    }
}
