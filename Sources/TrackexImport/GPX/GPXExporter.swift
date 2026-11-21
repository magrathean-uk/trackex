import Foundation
import TrackexCore

/// Writes one local day as a GPX 1.1 file: one track, one segment per continuous run.
///
/// Speed goes in a `trackex:speed` extension (metres per second), because GPX 1.1 has no `<speed>`
/// element on a track point; `GPXImporter` reads it back. Elevation and speed are written only where
/// the stored point has them. Times are UTC ISO 8601 with fractional seconds.
public enum GPXExporter {
    public static let extensionNamespace = "https://trackex.app/gpx/1"

    /// `trackex-YYYY-MM-DD.gpx`.
    public static func fileName(for day: LocalDay) -> String { "trackex-\(day).gpx" }

    /// The GPX file for `day`, or nil when nothing is left to export.
    ///
    /// Points hidden by a higher-priority source are left out, as on the map. Segments split where the
    /// map splits (breaks, arrivals, gaps over ten minutes, source switches) and wherever a clip circle
    /// (zones and deleted areas) removes a point or lies across the edge between two, so no line is
    /// implied through one.
    public static func data(for day: LocalDay, points: [Point], clipCircles: [ZoneCircle]) -> Data? {
        let segments = segments(of: points, clipCircles: clipCircles)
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
            for point in segment { xml += trackPoint(point) }
            xml += "</trkseg>\n"
        }
        xml += "</trk>\n</gpx>\n"
        return Data(xml.utf8)
    }

    /// Writes `data` as `name` in a fresh directory under `base`; a failed write leaves no directory.
    public static func writeFile(_ data: Data, named name: String, in base: URL) throws -> URL {
        let directory = base.appendingPathComponent("trackex-gpx-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let url = directory.appendingPathComponent(name)
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    /// The day's segments exactly as the map draws them (`RouteSegments`, over the displayed points),
    /// cut further wherever the map clips: a point inside a clip circle is dropped, and an edge that
    /// passes inside a circle (`CircleClip.crosses`) ends the segment even when both ends are outside.
    /// Coordinates are the values that will be written, so the privacy test sees what the file holds.
    static func segments(of points: [Point], clipCircles: [ZoneCircle]) -> [[Point]] {
        let circles = ZoneSet(circles: clipCircles).circles
        let zones = ZoneSet(circles: circles)
        let written = DisplayedPoints.displayed(points).map(writtenForm(of:))
        var result: [[Point]] = []
        for segment in RouteSegments.split(written) {
            var current: [Point] = []
            for point in segment {
                if isInside(point, zones) {
                    if !current.isEmpty { result.append(current) }
                    current = []
                    continue
                }
                if let last = current.last,
                   circles.contains(where: { CircleClip.crosses(from: last.coordinate, to: point.coordinate, circle: $0) }) {
                    result.append(current)
                    current = []
                }
                current.append(point)
            }
            if !current.isEmpty { result.append(current) }
        }
        return result
    }

    /// Whether the written point, or the same place on the other side of the antimeridian, is in a zone.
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
        if p.speed.isFinite, p.speed >= 0 {
            s += "<extensions><trackex:speed>\(number(p.speed))</trackex:speed></extensions>\n"
        }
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
