import Foundation

/// One Overland feature: the point plus the `device_id` that is part of its idempotency key.
public struct OverlandRecord: Sendable, Hashable {
    public var deviceID: String
    public var point: Point

    public init(deviceID: String, point: Point) {
        self.deviceID = deviceID
        self.point = point
    }
}

/// A deliberately dropped fix contributes only a boundary on its Watch install's stream.
public struct WatchPrivacyGap: Sendable, Hashable {
    public let deviceID: String
    public let afterMilliseconds: Int64

    public init(deviceID: String, afterMilliseconds: Int64) {
        self.deviceID = deviceID
        self.afterMilliseconds = afterMilliseconds
    }
}

public enum OverlandCodecError: Error, Equatable, CustomStringConvertible {
    /// More than `Contract.maxOverlandFeatures` features (the hub answers 400 `too_many_features`).
    case tooManyFeatures(Int)
    /// Anything else the hub rejects as `invalid_body`.
    case invalid(String)

    public var description: String {
        switch self {
        case .tooManyFeatures(let n): "too many features: \(n)"
        case .invalid(let reason): "invalid body: \(reason)"
        }
    }
}

/// Encodes and decodes the interface 2 body `{"locations":[GeoJSON Feature Point]}`. Decoding is all
/// or nothing and follows the validation rules of docs/api/hub-v1.md; encoding emits the same shape.
public enum OverlandCodec {
    /// `maxLength` of `device_id` in overland-batch.schema.json (counted in Unicode code points).
    static let maxDeviceIDLength = 128

    public static func decode(_ data: Data) throws -> [OverlandRecord] {
        let root: JSONValue
        do { root = try StrictJSON.parse(data) } catch { throw OverlandCodecError.invalid("\(error)") }
        guard case .object(let top) = root, case .array(let features)? = top["locations"] else {
            throw OverlandCodecError.invalid("locations missing or not an array")
        }
        guard !features.isEmpty else { throw OverlandCodecError.invalid("locations is empty") }
        guard features.count <= Contract.maxOverlandFeatures else { throw OverlandCodecError.tooManyFeatures(features.count) }
        return try features.enumerated().map { index, feature in
            do { return try record(feature) } catch let OverlandCodecError.invalid(reason) {
                throw OverlandCodecError.invalid("feature \(index): \(reason)")
            }
        }
    }

    public static func decodePoints(_ data: Data) throws -> [Point] {
        try decode(data).map(\.point)
    }

    public static func encode(_ records: [OverlandRecord], watchPrivacyGaps: [WatchPrivacyGap] = []) throws -> Data {
        guard !records.isEmpty else { throw OverlandCodecError.invalid("locations is empty") }
        guard records.count <= Contract.maxOverlandFeatures else { throw OverlandCodecError.tooManyFeatures(records.count) }
        let features = try records.map(feature)
        var body: [String: Any] = ["locations": features]
        if !watchPrivacyGaps.isEmpty {
            guard watchPrivacyGaps.count <= Contract.maxOverlandFeatures else {
                throw OverlandCodecError.invalid("too many Watch privacy gaps")
            }
            body["watch_privacy_gaps"] = watchPrivacyGaps.map { gap in
                ["device_id": gap.deviceID, "after_ms": gap.afterMilliseconds] as [String: Any]
            }
        }
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    public static func encode(_ points: [Point], deviceID: String) throws -> Data {
        try encode(points.map { OverlandRecord(deviceID: deviceID, point: $0) })
    }

    private static func feature(_ r: OverlandRecord) throws -> [String: Any] {
        let p = r.point
        guard (-90...90).contains(p.latitude), (-180...180).contains(p.longitude), p.course < 360 else {
            throw OverlandCodecError.invalid("point out of range")
        }
        guard p.speed.isFinite, p.horizontalAccuracy.isFinite, p.course.isFinite, p.altitude?.isFinite ?? true else {
            throw OverlandCodecError.invalid("non-finite number")
        }
        guard r.deviceID.unicodeScalars.count <= maxDeviceIDLength else {
            throw OverlandCodecError.invalid("device_id longer than \(maxDeviceIDLength) characters")
        }
        let timestamp = CivilTime.format(
            epochMilliseconds: p.timestamp.epochMilliseconds, offsetMinutes: p.utcOffsetMinutes, utcDesignator: false)
        var props: [String: Any] = [
            "timestamp": timestamp, "speed": p.speed, "horizontal_accuracy": p.horizontalAccuracy, "course": p.course,
            "device_id": r.deviceID, "trackex_source": p.source.rawValue
        ]
        if let altitude = p.altitude { props["altitude"] = altitude }
        if let event = p.event { props["trackex_event"] = event.rawValue }
        if p.synthetic { props["trackex_synthetic"] = true }
        if p.breakBefore { props["trackex_break"] = true }
        if p.keep { props["trackex_keep"] = true }
        if let run = p.importRun, p.source.isImport {
            guard isImportRunToken(run) else { throw OverlandCodecError.invalid("trackex_import_run is not a run token") }
            props["trackex_import_run"] = run
        }
        return [
            "type": "Feature",
            "geometry": ["type": "Point", "coordinates": [p.longitude, p.latitude]],
            "properties": props
        ]
    }

    /// `trackex_import_run` (DEC-060): 1 to 64 ASCII letters, digits or hyphens.
    public static func isImportRunToken(_ text: String) -> Bool {
        (1...64).contains(text.utf8.count)
            && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x2D }
    }

    // MARK: Decoding helpers

    /// The `properties` object with typed, validating accessors.
    private struct Props {
        let values: [String: JSONValue]

        func number(_ key: String) throws -> Double? {
            guard let v = values[key] else { return nil }
            guard case .number(let d) = v else { throw OverlandCodecError.invalid("\(key) is not a number") }
            return d
        }

        /// A number where negative means unknown, stored as -1.
        func unknownIfNegative(_ key: String) throws -> Double {
            let d = try number(key) ?? -1
            return d < 0 ? -1 : d
        }

        func flag(_ key: String) throws -> Bool {
            guard let v = values[key] else { return false }
            guard case .bool(let b) = v else { throw OverlandCodecError.invalid("\(key) is not a boolean") }
            return b
        }

        func string(_ key: String) throws -> String? {
            guard let v = values[key] else { return nil }
            guard case .string(let s) = v else { throw OverlandCodecError.invalid("\(key) is not a string") }
            return s
        }

        /// An enum member; `allowsNull` accepts JSON null as absent (only `trackex_event` allows it).
        func choice<T: RawRepresentable>(_ key: String, allowsNull: Bool = false) throws -> T? where T.RawValue == String {
            if allowsNull, case .null? = values[key] { return nil }
            guard let s = try string(key) else { return nil }
            guard let value = T(rawValue: s) else { throw OverlandCodecError.invalid("unknown \(key)") }
            return value
        }
    }

    private static func coordinate(_ f: [String: JSONValue]) throws -> Coordinate {
        guard case .object(let geometry)? = f["geometry"], case .string("Point")? = geometry["type"],
              case .array(let coordinates)? = geometry["coordinates"], (2...3).contains(coordinates.count),
              case .number(let lon) = coordinates[0], case .number(let lat) = coordinates[1]
        else { throw OverlandCodecError.invalid("geometry is not a Point with [lon, lat]") }
        guard geometry.keys.allSatisfy({ $0 == "type" || $0 == "coordinates" }) else {
            throw OverlandCodecError.invalid("geometry has members other than type and coordinates")
        }
        guard coordinates.count == 2 || coordinates[2].isNumber else {
            throw OverlandCodecError.invalid("third coordinate is not a number")
        }
        guard (-180...180).contains(lon), (-90...90).contains(lat) else {
            throw OverlandCodecError.invalid("coordinate out of range")
        }
        return Coordinate(latitude: lat, longitude: lon)
    }

    private static func record(_ feature: JSONValue) throws -> OverlandRecord {
        guard case .object(let f) = feature, case .string("Feature")? = f["type"] else {
            throw OverlandCodecError.invalid("not a Feature")
        }
        let position = try coordinate(f)
        guard case .object(let values)? = f["properties"] else { throw OverlandCodecError.invalid("properties missing") }
        let props = Props(values: values)
        guard let text = try props.string("timestamp") else { throw OverlandCodecError.invalid("timestamp missing") }
        guard let stamp = CivilTime.parse(text) else {
            throw OverlandCodecError.invalid("timestamp is not an ISO 8601 date-time with offset")
        }
        let course = try props.unknownIfNegative("course")
        guard course < 360 else { throw OverlandCodecError.invalid("course must be below 360") }
        let source: PointSource = try props.choice("trackex_source") ?? .overland
        let run = try props.string("trackex_import_run")
        if let run, !isImportRunToken(run) { throw OverlandCodecError.invalid("trackex_import_run is not a run token") }
        let point = Point(
            timestamp: Date(epochMilliseconds: stamp.epochMilliseconds), utcOffsetMinutes: stamp.offsetMinutes,
            latitude: position.latitude, longitude: position.longitude, altitude: try props.number("altitude"),
            horizontalAccuracy: try props.unknownIfNegative("horizontal_accuracy"),
            speed: try props.unknownIfNegative("speed"), course: course, source: source,
            event: try props.choice("trackex_event", allowsNull: true),
            synthetic: try props.flag("trackex_synthetic"), breakBefore: try props.flag("trackex_break"),
            keep: try props.flag("trackex_keep"), importRun: source.isImport ? run : nil)
        guard point.hasDay else { throw OverlandCodecError.invalid("timestamp is outside years 1 to 9999") }
        let deviceID = try props.string("device_id") ?? ""
        guard deviceID.unicodeScalars.count <= maxDeviceIDLength else {
            throw OverlandCodecError.invalid("device_id longer than \(maxDeviceIDLength) characters")
        }
        return OverlandRecord(deviceID: deviceID, point: point)
    }
}
