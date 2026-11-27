import Foundation

/// Strips one diagnostics line for an export (round 3 blocker 6): no coordinate and no zone field leaves the device
/// in a shared log, whatever zones exist now and whatever build wrote the line. What stays is accuracy, speed,
/// timing and event kinds. A line that is not a JSON object is dropped.
public enum LogStripping {
    /// Whether a field key names a position or zone geometry: a latitude or longitude under any prefix, a radius,
    /// or anything about a zone (`zone_edge_m`, `zone_radius_m`, `zone_lat`).
    static func isLocation(_ key: String) -> Bool {
        let lower = key.lowercased()
        return ["lat", "lon", "latitude", "longitude", "radius_m"].contains(lower)
            || lower.hasSuffix("_lat") || lower.hasSuffix("_lon") || lower.hasSuffix("_latitude")
            || lower.hasSuffix("_longitude") || lower.hasSuffix("radius_m") || lower.hasPrefix("zone_")
    }

    public static func strip(_ line: Data) -> Data {
        guard var object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return Data() }
        if let fields = object["fields"] as? [String: Any] {
            object["fields"] = fields.filter { !isLocation($0.key) }
        }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    /// Every line of a JSON-lines export, each stripped and newline-terminated.
    public static func stripLines(_ data: Data) -> Data {
        var out = Data()
        for slice in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            let stripped = strip(Data(slice))
            guard !stripped.isEmpty else { continue }
            out.append(stripped)
            out.append(0x0A)
        }
        return out
    }
}
