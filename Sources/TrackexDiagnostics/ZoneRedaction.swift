import Foundation
import TrackexCore

/// Redacts one diagnostics line for an export (round 2 review, #213): zone centres are removed from every line,
/// and a position inside `zones` loses its coordinates. Lines an older build wrote carry both, so an export runs
/// every line through this whatever build wrote it. A line that is not a JSON object is dropped.
public enum ZoneRedaction {
    /// Coordinate pairs a line may carry, by key prefix.
    static let pairs = ["", "phone_", "zone_"]

    public static func redact(_ line: Data, zones: ZoneSet) -> Data {
        guard var object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return Data() }
        guard var fields = object["fields"] as? [String: Any] else { return line }
        let kind = object["kind"] as? String
        for prefix in pairs {
            let latKey = prefix + "lat", lonKey = prefix + "lon"
            guard fields[latKey] != nil || fields[lonKey] != nil else { continue }
            let isZoneCentre = prefix == "zone_" || (prefix.isEmpty && kind == "zone")
            let inside = (fields[latKey] as? Double).flatMap { lat in
                (fields[lonKey] as? Double).map { zones.contains(Coordinate(latitude: lat, longitude: $0)) }
            } ?? true
            if isZoneCentre || inside {
                fields[latKey] = nil
                fields[lonKey] = nil
            }
        }
        object["fields"] = fields
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    /// Every line of a JSON-lines export, each redacted and newline-terminated.
    public static func redactLines(_ data: Data, zones: ZoneSet) -> Data {
        var out = Data()
        for slice in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            let redacted = redact(Data(slice), zones: zones)
            guard !redacted.isEmpty else { continue }
            out.append(redacted)
            out.append(0x0A)
        }
        return out
    }
}
