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
    /// Points hidden by a higher-priority source are left out, as on the map, and so is every point
    /// inside `clipCircles` (zones and deleted areas); the first point after a gap that leaves starts
    /// a new segment, so no line is implied across it.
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

    static func segments(of points: [Point], clipCircles: [ZoneCircle]) -> [[Point]] {
        let zones = ZoneSet(circles: clipCircles)
        var result: [[Point]] = []
        var current: [Point] = []
        var cut = false
        let ordered = DisplayedPoints.displayed(points).enumerated()
            .sorted { ($0.element.timestamp, $0.offset) < ($1.element.timestamp, $1.offset) }.map(\.element)
        for point in ordered {
            if !zones.isEmpty, zones.contains(point) {
                cut = true
                continue
            }
            if point.breakBefore || cut, !current.isEmpty {
                result.append(current)
                current = []
            }
            cut = false
            current.append(point)
        }
        if !current.isEmpty { result.append(current) }
        return result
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

    private static func time(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt))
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
